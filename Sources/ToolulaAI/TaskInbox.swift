import Foundation
import Security
import ToolulaCore

/// One account per service on this Mac. Keys are never part of workspace state.
private actor TaskKeychain {
    struct Failure: LocalizedError {
        let source: TaskSource
        var errorDescription: String? { String(localized: "无法访问 \(source.name) 钥匙串条目，请检查授权。") }
    }
    let source: TaskSource
    init(_ source: TaskSource) { self.source = source }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: AppEdition.keychain("com.toolula.ai.\(source.rawValue)"),
         kSecAttrAccount as String: "personal"]
    }

    func read() throws -> TaskAccount? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw Failure(source: source) }
        // The Linear key is shared with the Bot triggers, which expect the key alone.
        if source == .linear { return String(data: data, encoding: .utf8).map { TaskAccount(site: TaskInbox.linear, token: $0) } }
        guard let account = try? JSONDecoder().decode(TaskAccount.self, from: data) else { throw Failure(source: source) }
        return account
    }

    func save(_ account: TaskAccount) throws {
        let data = source == .linear ? Data(account.token.utf8) : try JSONEncoder().encode(account)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Orkyn · " + source.name
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(source: source) }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(source: source) }
    }
}

@MainActor
final class TaskInbox: ObservableObject {
    private static let all = Dictionary(uniqueKeysWithValues: TaskSource.allCases.map { ($0, TaskInbox($0)) })
    static func of(_ source: TaskSource) -> TaskInbox { all[source]! }
    nonisolated static let linear = URL(string: "https://linear.app")!

    let source: TaskSource
    private let vault: TaskKeychain
    @Published var selected: String?
    @Published private(set) var busy = false
    @Published private(set) var connected = false
    /// The service no longer accepts the saved key: ask for a new one.
    @Published private(set) var rejected = false
    @Published private(set) var page: TaskPage?
    @Published private(set) var mine = true
    @Published private(set) var cursors: [String] = []
    @Published private(set) var error: String?
    @Published private(set) var ready = false

    private init(_ source: TaskSource) {
        self.source = source
        vault = TaskKeychain(source)
    }

    func start() {
        if !ready { load() }
    }

    func load(account: TaskAccount? = nil, mine: Bool = true, cursors: [String] = []) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false; ready = true }
            do {
                #if TOOLULA_SELFTEST
                if SelfTest.isActive {
                    guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
                          let data = try? Data(contentsOf: URL(fileURLWithPath: home).appendingPathComponent(source.rawValue + ".json"))
                    else { return }
                    page = source == .linear ? try LinearClient.fixture(data).tasks : try TaskClient.fixture(source, data)
                    connected = true
                    return
                }
                #endif
                let login: TaskAccount
                if let account { login = account }
                else if let saved = try await vault.read() { login = saved; connected = true }
                else { connected = false; page = nil; return }
                let fresh = source == .linear
                    ? try await LinearClient().list(key: login.token, mine: mine, after: cursors.last).tasks
                    : try await TaskClient(source).list(login, mine: mine, after: cursors.last)
                if let account { try await vault.save(account) }
                self.mine = mine
                self.cursors = cursors
                connected = true
                rejected = false
                page = fresh
            } catch {
                switch error {
                case LinearClient.Failure.access, TaskClient.Failure.access:
                    if account == nil { page = nil; rejected = true }
                default: break
                }
                self.error = error.localizedDescription
            }
        }
    }

    func disconnect() {
        guard !busy, connected else { return }
        #if TOOLULA_SELFTEST
        if SelfTest.isActive { return }
        #endif
        busy = true
        Task {
            defer { busy = false }
            do {
                try await vault.remove()
                connected = false
                rejected = false
                page = nil
                mine = true
                cursors = []
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
