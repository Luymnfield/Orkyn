import Darwin
import Foundation

/// Tells other Orkyn processes of the same data folder that this one is there. The system releases it, even after a crash.
public final class Presence: Sendable {
    public enum Role: String, Sendable {
        /// The app with its windows. Several copies may run.
        case app
        /// The process that goes on with workflows after the app has quit. Only one.
        case keeper
    }

    private let fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    private static func open(_ role: Role, _ layout: CorePathLayout) -> Int32? {
        try? FileManager.default.createDirectory(at: layout.data, withIntermediateDirectories: true)
        // Not passed on to child processes, which may outlive this one.
        let fd = Darwin.open(layout.data.appendingPathComponent(role.rawValue + ".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        return fd >= 0 ? fd : nil
    }

    /// Nil when another keeper has it.
    public static func hold(_ role: Role, _ layout: CorePathLayout = .default) -> Presence? {
        guard let fd = open(role, layout) else { return nil }
        // `held` takes the lock for an instant, so the app waits for it.
        guard flock(fd, role == .app ? LOCK_SH : LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return Presence(fd: fd)
    }

    public static func held(_ role: Role, _ layout: CorePathLayout = .default) -> Bool {
        guard let fd = open(role, layout) else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0
    }
}
