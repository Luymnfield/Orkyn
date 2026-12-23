import Foundation
import Security
import ToolulaCore

/// One Linear account for this Mac. The API key is never part of workspace state.
private actor LinearKeychain {
    enum Failure: LocalizedError {
        case access
        var errorDescription: String? { String(localized: "无法访问 Linear 钥匙串条目，请检查授权。") }
    }
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: AppEdition.keychain("com.toolula.ai.linear"),
         kSecAttrAccount as String: "personal"]
    }

    func read() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let key = String(data: data, encoding: .utf8) else { throw Failure.access }
        return key
    }

    func save(_ key: String) throws {
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrLabel as String] = "Orkyn · Linear"
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.access }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.access }
    }
}

@MainActor
final class LinearInbox: ObservableObject {
    static let shared = LinearInbox()
    private let vault = LinearKeychain()
    @Published var selected: UUID?
    @Published private(set) var busy = false
    @Published private(set) var connected = false
    @Published private(set) var page: LinearPage?
    @Published private(set) var mine = true
    @Published private(set) var cursors: [String] = []
    @Published private(set) var error: String?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        load()
    }

    func load(key: String? = nil, mine: Bool = true, cursors: [String] = []) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                #if TOOLULA_SELFTEST
                if SelfTest.isActive {
                    guard CommandLine.arguments.contains("--linear-test"),
                          let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
                    let data = try Data(contentsOf: URL(fileURLWithPath: home).appendingPathComponent("linear.json"))
                    page = try LinearClient.fixture(data)
                    connected = true
                    return
                }
                #endif
                let token: String
                if let key { token = key }
                else if let saved = try await vault.read() { token = saved; connected = true }
                else { connected = false; page = nil; return }
                let fresh = try await LinearClient().list(key: token, mine: mine, after: cursors.last)
                if let key { try await vault.save(key) }
                self.mine = mine
                self.cursors = cursors
                connected = true
                page = fresh
            } catch {
                if case LinearClient.Failure.access = error { page = nil }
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
                page = nil
                mine = true
                cursors = []
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
