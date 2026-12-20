import Foundation
import Darwin

/// A snapshot of one checkout. All paths are relative to its root.
public struct WorktreeFiles: Sendable {
    public struct Item: Identifiable, Sendable {
        public let path: String
        public let name: String
        public let isFolder: Bool
        public var id: String { path }
    }

    public enum ReadError: Error { case invalidPath, tooLarge, notText }
    public let paths: [String]
    private let folders: [String: [Item]]
    private let root: URL

    public func children(of path: String = "") -> [Item] { folders[path] ?? [] }

    public init(root: URL, includeIgnored: Bool = false) async throws {
        let root = root.resolvingSymlinksInPath()
        self.root = root
        let fm = FileManager.default
        var files: [String] = []
        if fm.fileExists(atPath: root.appendingPathComponent(".git").path) {
            let listing = try WorkspaceManager.runGit(
                ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--deduplicate"], cwd: root.path)
            for name in listing.split(separator: "\0") {
                try Task.checkCancellation()
                let path = String(name)
                var info = stat()
                guard lstat(root.appendingPathComponent(path).path, &info) == 0,
                      info.st_mode & S_IFMT == S_IFREG else { continue }
                files.append(path)
            }
        }
        if includeIgnored || !fm.fileExists(atPath: root.appendingPathComponent(".git").path) {
            _ = try root.checkResourceIsReachable()
            guard let iterator = fm.enumerator(atPath: root.path) else { throw CocoaError(.fileReadNoPermission) }
            while let path = iterator.nextObject() as? String {
                try Task.checkCancellation()
                let name = (path as NSString).lastPathComponent
                let type = iterator.fileAttributes?[.type] as? FileAttributeType
                if type == .typeDirectory {
                    if name.hasPrefix(".") || name == "node_modules" { iterator.skipDescendants() }
                } else if type == .typeRegular && !name.hasPrefix(".") {
                    files.append(path)
                }
            }
        }
        paths = Set(files).sorted()
        var groups: [String: [Item]] = [:]
        for path in paths {
            try Task.checkCancellation()
            var parent = ""
            for part in path.split(separator: "/") {
                let name = String(part)
                let child = parent.isEmpty ? name : parent + "/" + name
                let folder = child != path
                if !folder || groups[child] == nil {
                    groups[parent, default: []].append(Item(path: child, name: name, isFolder: folder))
                    if folder { groups[child] = [] }
                }
                parent = child
            }
        }
        folders = groups.mapValues { items in
            items.sorted { a, b in
                a.isFolder == b.isFolder ? a.name.localizedStandardCompare(b.name) == .orderedAscending : a.isFolder
            }
        }
    }

    /// Check at open time too. An indexed file may have been replaced since the last refresh.
    public static func read(root: URL, path: String, limit: Int = 8 * 1024 * 1024) throws -> String {
        let bytes = try readBytes(root: root, path: path, limit: limit)
        guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else { throw ReadError.notText }
        return text
    }

    public static func previewBytes(root: URL, path: String) throws -> Data {
        try readBytes(root: root, path: path, limit: 64 * 1024 * 1024)
    }

    static func readBytes(root: URL, path: String, limit: Int) throws -> Data {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { throw ReadError.invalidPath }
        // The root itself may have a system alias (e.g. /var -> /private/var).
        let directory = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        let fd = openat(directory, path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ReadError.invalidPath }
        guard info.st_size <= limit else { throw ReadError.tooLarge }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw ReadError.tooLarge }
        return bytes
    }

    public func text(at path: String, limit: Int) throws -> String {
        try Self.read(root: root, path: path, limit: limit)
    }
}
