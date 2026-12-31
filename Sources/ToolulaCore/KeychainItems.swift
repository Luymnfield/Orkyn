import Foundation
import Security

/// Reads saved keys. After an update macOS may ask for the Mac password first, and the reading thread stands still until someone answers.
/// So: whether something is saved is asked with `exists`, which never asks for a password, and the content is read with `load`, away from the main thread.
public enum KeychainItems {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var reading: [UUID: String] = [:]
        var slow = Set<UUID>()
        var changed: (@Sendable (Bool) -> Void)?
    }
    private static let state = State()

    /// Called with `true` when a read takes long enough that macOS is probably asking, and with `false` once no read waits any more.
    public static func onWait(_ changed: (@Sendable (Bool) -> Void)?) { state.lock.withLock { state.changed = changed } }

    /// Runs `job`, which reads the content of this item, and notes that it is being read.
    static func reading<T>(_ service: String, _ account: String, patience: TimeInterval = 1, _ job: () throws -> T) rethrows -> T {
        let id = UUID()
        state.lock.withLock { state.reading[id] = service + "\n" + account }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + patience) {
            let changed = state.lock.withLock { () -> (@Sendable (Bool) -> Void)? in
                guard state.reading[id] != nil else { return nil }
                state.slow.insert(id)
                return state.slow.count == 1 ? state.changed : nil
            }
            changed?(true)
        }
        defer {
            let changed = state.lock.withLock { () -> (@Sendable (Bool) -> Void)? in
                state.reading[id] = nil
                return state.slow.remove(id) != nil && state.slow.isEmpty ? state.changed : nil
            }
            changed?(false)
        }
        return try job()
    }

    /// The content of one item. Waits as long as macOS asks for a password.
    public static func copy(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        reading(query[kSecAttrService as String] as? String ?? "", query[kSecAttrAccount as String] as? String ?? "") {
            var query = query
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var output: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &output)
            return (status, output as? Data)
        }
    }

    /// Never asks for a password. macOS holds an item while it asks about it, so an item that is being read is not touched; it exists.
    public static func exists(_ query: [String: Any]) -> Bool {
        let name = (query[kSecAttrService as String] as? String ?? "") + "\n" + (query[kSecAttrAccount as String] as? String ?? "")
        return isReading(name) || SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func isReading(_ name: String) -> Bool { state.lock.withLock { state.reading.values.contains(name) } }

    /// Runs a read on a thread that may stand still.
    public static func load<T: Sendable>(_ job: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(with: Result { try job() }) }
        }
    }

    public static func load<T: Sendable>(_ job: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: job()) } }
    }
}
