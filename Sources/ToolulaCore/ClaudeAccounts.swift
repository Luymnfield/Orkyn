import Foundation
import Security

public struct ClaudeAccount: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case api, login }
    public let id: UUID
    public let label: String
    public let kind: Kind
    public let enabled: Bool
    public let depleted: Bool
}

public struct ClaudeRouting: Equatable, Sendable {
    public var managed = false
    public var automatic = false
    public var cloud = false
    public init() {}
}

protocol ClaudeVault: Sendable {
    func add(_ secret: String, id: UUID) throws
    func remove(_ id: UUID) throws
    func read(_ id: UUID) throws -> String
}

private struct SystemVault: ClaudeVault {
    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: AppEdition.keychain("com.toolula.orkyn.claude"),
         kSecAttrAccount as String: id.uuidString,
         kSecAttrSynchronizable as String: false]
    }

    func add(_ secret: String, id: UUID) throws {
        var item = query(id)
        item[kSecValueData as String] = Data(secret.utf8)
        item[kSecAttrLabel as String] = "Orkyn · Claude"
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ClaudeAccounts.Failure.keychain }
    }

    func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ClaudeAccounts.Failure.keychain }
    }

    func read(_ id: UUID) throws -> String {
        var item = query(id)
        item[kSecReturnData as String] = true
        var output: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &output) == errSecSuccess,
              let data = output as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty
        else { throw ClaudeAccounts.Failure.keychain }
        return value
    }
}

public struct ClaudeAccounts: Sendable {
    public enum Failure: LocalizedError {
        case keychain, invalid, unavailable, balance, duplicate
        /// The key ran out after the turn did some work. Continue the same Claude session with another key.
        case drained(session: UUID?)
        public var errorDescription: String? {
            switch self {
            case .keychain: return String(localized: "无法访问 Claude 钥匙串条目，请检查授权。")
            case .invalid: return String(localized: "请填写账号名称和有效的 Claude 凭据。")
            case .duplicate: return String(localized: "账号名称已存在。")
            case .unavailable: return String(localized: "没有可用的 Claude 账号，请在设置中检查。")
            case .balance: return String(localized: "Claude 余额不足，请充值后恢复账号或选择其他账号。")
            case .drained: return String(localized: "Claude 余额在任务中途耗尽，已完成的进度已保留。充值或添加账号后发送“继续”即可接着做。")
            }
        }
    }

    private let sql: SQLiteDB
    private let vault: any ClaudeVault
    public init(_ db: ToolulaDatabase) { self.init(db, vault: SystemVault()) }
    init(_ db: ToolulaDatabase, vault: any ClaudeVault) { sql = db.db; self.vault = vault }

    public func routing() throws -> ClaudeRouting {
        guard let row = try sql.query("SELECT * FROM claude_routing WHERE id=1").first else { throw Failure.unavailable }
        var result = ClaudeRouting()
        result.managed = row.bool("managed")
        result.automatic = row.bool("automatic")
        result.cloud = row.bool("cloud")
        return result
    }

    public func save(_ policy: ClaudeRouting) throws {
        try sql.run("UPDATE claude_routing SET managed=?,automatic=?,cloud=? WHERE id=1",
                    [policy.managed, policy.automatic, policy.cloud].map { .int($0 ? 1 : 0) })
    }

    public func list() throws -> [ClaudeAccount] {
        try sql.query("SELECT * FROM claude_accounts ORDER BY priority DESC, rowid").map { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
                  let label = row.string("label"), let kind = row.string("kind").flatMap(ClaudeAccount.Kind.init)
            else { throw Failure.invalid }
            return ClaudeAccount(id: id, label: label, kind: kind, enabled: row.bool("enabled"), depleted: row.bool("depleted"))
        }
    }

    public func add(label: String, kind: ClaudeAccount.Kind, secret: String) throws {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, !name.contains("sk-"), !value.isEmpty, !name.contains(value),
              value.utf8.allSatisfy({ (33...126).contains($0) }), value.utf8.count <= 4096,
              kind == .api, !value.hasPrefix("sk-ant-oat") else { throw Failure.invalid }
        guard try !list().contains(where: { $0.label.caseInsensitiveCompare(name) == .orderedSame }) else { throw Failure.duplicate }
        let id = UUID()
        try vault.add(value, id: id)
        do {
            try sql.run("INSERT INTO claude_accounts(id,label,kind) VALUES (?,?,?)",
                        [.text(id.uuidString), .text(name), .text(kind.rawValue)])
        } catch {
            try? vault.remove(id)
            throw error
        }
    }

    public func remove(_ id: UUID) throws {
        guard try list().contains(where: { $0.id == id }) else { throw Failure.unavailable }
        try vault.remove(id)
        try sql.run("DELETE FROM claude_accounts WHERE id=?", [.text(id.uuidString)])
    }

    public func prefer(_ id: UUID) throws {
        try sql.run("UPDATE claude_accounts SET priority=(SELECT MAX(priority)+1 FROM claude_accounts) WHERE id=?", [.text(id.uuidString)])
    }

    public func enable(_ id: UUID, _ enabled: Bool) throws {
        try sql.run("UPDATE claude_accounts SET enabled=? WHERE id=?", [.int(enabled ? 1 : 0), .text(id.uuidString)])
    }

    public func setDepleted(_ id: UUID, _ depleted: Bool) throws {
        try sql.run("UPDATE claude_accounts SET depleted=?, retry_at=? WHERE id=?",
                    [.int(depleted ? 1 : 0), depleted ? .double(Date().timeIntervalSince1970 + 900) : .null, .text(id.uuidString)])
    }

    // Only the original job may test a previously rejected account. No paid probe.
    static let readySQL = """
        EXISTS (SELECT 1 FROM claude_accounts a JOIN claude_routing r ON r.id=1
                WHERE r.managed=1 AND r.automatic=1 AND a.enabled=1 AND a.kind='api'
                AND NOT EXISTS (SELECT 1 FROM claude_accounts WHERE kind='login' AND enabled=1)
                AND (a.depleted=0 OR a.retry_at IS NULL OR a.retry_at<=CAST(strftime('%s','now') AS REAL)))
        """

    func autoResume() throws -> Bool {
        let policy = try routing()
        return policy.managed && policy.automatic
    }

    /// A fixed list per turn. New accounts never join a request in flight.
    public func candidates(cloud: Bool = false, retrying: Bool = false) throws -> [ClaudeAccount] {
        let policy = try routing()
        if retrying && (!policy.managed || !policy.automatic) { throw Failure.unavailable }
        guard cloud ? policy.cloud : policy.managed else { return [] }
        let configured = try list().filter(\.enabled)
        // Do not silently charge another key after an upgrade. Require an explicit
        // removal or disabling of any legacy subscription entries first.
        if !cloud && configured.contains(where: { $0.kind == .login }) { throw Failure.unavailable }
        let enabled = configured.filter { $0.kind == .api }
        guard let primary = enabled.first else { throw Failure.unavailable }
        if !policy.automatic {
            guard !primary.depleted else { throw Failure.balance }
            return [primary]
        }
        var available = enabled.filter { !$0.depleted }
        if retrying {
            let due = try sql.query("SELECT id FROM claude_accounts WHERE depleted=1 AND (retry_at IS NULL OR retry_at<=?)",
                                    [.double(Date().timeIntervalSince1970)]).compactMap { $0.string("id") }
            available += enabled.filter { $0.depleted && due.contains($0.id.uuidString) }
        }
        guard !available.isEmpty else { throw Failure.balance }
        return available
    }

    public func credential(for account: ClaudeAccount, cloud: Bool = false, retrying: Bool = false) throws -> String {
        guard try candidates(cloud: cloud, retrying: retrying).contains(account) else { throw Failure.unavailable }
        return try vault.read(account.id)
    }

    public func terminalEnvironment() throws -> [String: String] {
        guard let account = try candidates().first else { return [:] }
        return Self.environment(account, value: try credential(for: account))
    }

    static func environment(_ account: ClaudeAccount, value: String) -> [String: String] {
        ["ANTHROPIC_API_KEY": value,
         "ANTHROPIC_BASE_URL": "https://api.anthropic.com"]
    }

    static func merge(_ overrides: [String: String], into env: inout [String: String]) {
        if overrides["ANTHROPIC_API_KEY"] != nil || overrides["CLAUDE_CODE_OAUTH_TOKEN"] != nil {
            for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
                        "ANTHROPIC_CUSTOM_HEADERS", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"] {
                env.removeValue(forKey: key)
            }
        }
        env.merge(overrides) { _, value in value }
    }

    /// Sent with `--resume` after a key runs out mid-turn.
    public static let continuation = "上一轮因 API 账号余额耗尽被中断，现已切换账号。请检查当前进度，从中断处继续完成原任务，不要重复已完成的步骤。"

    static func insufficient(_ message: String) -> Bool {
        let value = message.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return ["credit balance is too low", "your credit balance is too low", "insufficient credits",
                "insufficient balance", "insufficient credit balance"].contains { value == $0 || value.hasPrefix($0 + " ") || value.hasPrefix($0 + ".") }
    }

    public static func insufficient(status: Int, body: String) -> Bool {
        guard status == 400 || status == 402,
              let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? AgentJSON,
              let error = json["error"] as? AgentJSON, let type = error["type"] as? String,
              let message = error["message"] as? String else { return false }
        return ["billing_error", "invalid_request_error"].contains(type) && insufficient(message)
    }
}

/// Accept only Claude's structured, pre-generation rejection. Never infer a
/// billing failure from assistant text, stderr, an HTTP rate limit or a tool.
struct ClaudeBilling {
    private let previousUSD: Double
    init(previousUSD: Double = 0) { self.previousUSD = previousUSD }

    private var untouched = true
    private var rejected = false
    private(set) var synthetic = false
    /// A structured billing rejection after the turn already did some work.
    private(set) var exhausted = false
    private(set) var session: UUID?
    var retryable: Bool { untouched && rejected }
    var drained: Bool { exhausted && !retryable }

    mutating func inspect(_ line: Data) {
        synthetic = false
        if let json = try? JSONSerialization.jsonObject(with: line) as? AgentJSON {
            if let id = (json["session_id"] as? String).flatMap(UUID.init(uuidString:)) { session = id }
            if json["type"] as? String == "result", json["is_error"] as? Bool == true,
               let text = json["result"] as? String, ClaudeAccounts.insufficient(text) { exhausted = true }
        }
        guard let json = try? JSONSerialization.jsonObject(with: line) as? AgentJSON,
              let type = json["type"] as? String, !rejected else { untouched = false; return }
        switch type {
        case "system" where ["init", "status"].contains(json["subtype"] as? String): break
        case "assistant" where json["error"] as? String == "billing_error":
            guard let message = json["message"] as? AgentJSON, message["model"] as? String == "<synthetic>",
                  let blocks = message["content"] as? [AgentJSON], blocks.allSatisfy({ $0["type"] as? String == "text" })
            else { untouched = false; return }
            synthetic = true
        case "result":
            guard json["is_error"] as? Bool == true, let text = json["result"] as? String,
                  ClaudeAccounts.insufficient(text), let usage = json["usage"] as? AgentJSON,
                  usage["input_tokens"] as? Int == 0, usage["output_tokens"] as? Int == 0,
                  json["total_cost_usd"] == nil || json["total_cost_usd"] as? Double == 0 ||
                    json["total_cost_usd"] as? Double == previousUSD,
                  ["input_tokens","output_tokens","cache_read_input_tokens","cache_creation_input_tokens"].allSatisfy({
                      (usage[$0] as? Int ?? 0) == 0
                  }) else { untouched = false; return }
            rejected = true
        default: untouched = false
        }
    }
}
