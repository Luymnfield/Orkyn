import Foundation

/// What a terminal needs to come back after the app was closed.
public struct SavedTerminal: Codable, Sendable, Equatable {
    public var handle: String
    public var worktreeId: String?
    /// The folder the shell was in, not the one it started in.
    public var folder: String
    public var title: String
    /// Can be run again with one click. Never runs by itself.
    public var command: String?
    /// The agent whose own interface was open here.
    public var agent: String?
    public var rows: Int
    public var cols: Int
    /// How many lines the person had scrolled up. `nil` at the end.
    public var above: Int?
    public var savedAt: Date
}

/// Files for tabs that outlive the app: one per terminal and one per web page. Only the user can read them.
public final class RestoreStore: @unchecked Sendable {
    public static let shared = RestoreStore(folder: CorePathLayout.default.data.appendingPathComponent("Restore", isDirectory: true))
    private static let key = "restoreTabs"
    /// Off: nothing is written, and what was there is gone.
    public static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
            if !newValue { shared.prune(keeping: []) }
        }
    }

    private let folder: URL
    private let lock = NSLock()

    public init(folder: URL) { self.folder = folder }

    /// Names come from stored layouts, so they must not lead anywhere else.
    private func file(_ name: String, _ kind: String) -> URL? {
        guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        return folder.appendingPathComponent(name + "." + kind)
    }

    private func write(_ data: Data, to file: URL?) {
        guard let file else { return }
        lock.lock()
        defer { lock.unlock() }
        let files = FileManager.default
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { NSLog("Could not save a tab for the next launch: %@", error.localizedDescription) }
    }

    // MARK: Terminals

    /// One line that describes the terminal, then its output as it came.
    public func save(_ terminal: SavedTerminal, output: Data) {
        guard let head = try? JSONEncoder().encode(terminal) else { return }
        write(head + Data([10]) + output, to: file(terminal.handle, "term"))
    }

    public func terminal(_ handle: String) -> (terminal: SavedTerminal, output: Data)? {
        guard let file = file(handle, "term"), let data = try? Data(contentsOf: file), let end = data.firstIndex(of: 10),
              let terminal = try? JSONDecoder().decode(SavedTerminal.self, from: data[..<end]) else { return nil }
        return (terminal, Data(data[(end + 1)...]))
    }

    public func hasTerminal(_ handle: String) -> Bool {
        file(handle, "term").map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    // MARK: Web pages

    public func savePage(_ id: String, _ state: Data) { write(state, to: file(id, "page")) }
    public func page(_ id: String) -> Data? { file(id, "page").flatMap { try? Data(contentsOf: $0) } }

    // MARK: Cleaning up

    public func remove(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        for kind in ["term", "page"] { if let file = file(name, kind) { try? FileManager.default.removeItem(at: file) } }
    }

    /// Everything that no tab refers to any more.
    public func prune(keeping names: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        let files = FileManager.default
        for file in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where ["term", "page"].contains(file.pathExtension) && !names.contains(file.deletingPathExtension().lastPathComponent) {
            try? files.removeItem(at: file)
        }
    }
}

extension WorkspacePaneNode {
    /// The names under which this layout's terminals and web pages are saved.
    public var savedNames: Set<String> {
        switch self {
        case .leaf(_, let tabs, _):
            return Set(tabs.compactMap { tab in
                switch tab.kind {
                case .terminal(let handle): return handle
                case .browser(let page, _, _): return page
                default: return nil
                }
            })
        case .split(_, _, _, let first, let second): return first.savedNames.union(second.savedNames)
        }
    }
}
