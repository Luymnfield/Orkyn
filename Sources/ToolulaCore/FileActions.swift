import Darwin
import Foundation

/// Creates, renames, moves and removes files of one workspace. Paths are relative to its root.
/// Nothing is overwritten, nothing outside is reached through a link, and what is removed goes to the Trash.
public struct FileActions: Sendable {
    public enum Issue: LocalizedError, Equatable {
        case exists(String), name, protected, missing(String), inside
        public var errorDescription: String? {
            switch self {
            case .exists(let name): return String(localized: "这里已经有“\(name)”了。")
            case .name: return String(localized: "这个名称不能用。")
            case .protected: return String(localized: "Git 自己的文件不能在这里改动。")
            case .missing(let name): return String(localized: "找不到“\(name)”，可能已经被移走。")
            case .inside: return String(localized: "文件夹不能放进它自己里面。")
            }
        }
    }

    /// What happened, so that it can be taken back.
    public enum Step: Equatable, Sendable {
        case made(String), moved(from: String, to: String), trashed(String, URL)
    }

    public let root: URL
    var recycle: @Sendable (URL) throws -> URL = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return (result as URL?) ?? url
    }
    public init(root: URL) { self.root = root }
    public init(root: URL, recycle: @escaping @Sendable (URL) throws -> URL) { self.root = root; self.recycle = recycle }

    /// `name` may contain folders that do not exist yet. Returns the new path and the topmost thing that was made.
    public func create(_ name: String, in folder: String = "", isFolder: Bool) throws -> (path: String, step: Step) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFolder = isFolder || trimmed.hasSuffix("/")
        guard !trimmed.hasPrefix("/") else { throw Issue.name }
        let new = trimmed.split(separator: "/").map(String.init)
        guard !new.isEmpty else { throw Issue.name }
        let parts = folder.split(separator: "/").map(String.init) + new
        try check(parts)
        var directory = try descriptor("")
        defer { close(directory) }
        var made: String?
        for (index, part) in parts.enumerated() {
            let path = parts[...index].joined(separator: "/")
            if index == parts.count - 1 {
                if isFolder {
                    guard mkdirat(directory, part, 0o755) == 0 else { throw failure(part) }
                } else {
                    let file = openat(directory, part, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o644)
                    guard file >= 0 else { throw failure(part) }
                    close(file)
                }
                return (path, .made(made ?? path))
            }
            if mkdirat(directory, part, 0o755) == 0 { made = made ?? path }
            else if errno != EEXIST { throw failure(part) }
            let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard next >= 0 else { throw errno == ENOTDIR || errno == ELOOP ? Issue.exists(part) : failure(part) }
            close(directory)
            directory = next
        }
        throw Issue.name
    }

    public func rename(_ path: String, to name: String) throws -> Step {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.contains("/") else { throw Issue.name }
        let parent = (path as NSString).deletingLastPathComponent
        return try move(path, to: parent.isEmpty ? name : parent + "/" + name)
    }

    public func move(_ path: String, into folder: String) throws -> Step {
        let name = (path as NSString).lastPathComponent
        return try move(path, to: folder.isEmpty ? name : folder + "/" + name)
    }

    private func move(_ path: String, to target: String) throws -> Step {
        try check(parts(path))
        try check(parts(target))
        guard !target.hasPrefix(path + "/") else { throw Issue.inside }
        let (from, name) = try parent(path), (to, new) = try parent(target)
        defer { close(from); close(to) }
        guard renameatx_np(from, name, to, new, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Issue.exists(new) : failure(name)
        }
        return .moved(from: path, to: target)
    }

    /// A copy beside the original, or a copy of something from elsewhere on this Mac.
    public func duplicate(_ path: String) throws -> (path: String, step: Step) {
        try check(parts(path))
        try present(path)
        return try bring(root.appendingPathComponent(path), into: (path as NSString).deletingLastPathComponent)
    }

    public func bring(_ source: URL, into folder: String) throws -> (path: String, step: Step) {
        let original = source.lastPathComponent
        try check(parts(folder) + [original])
        let directory = try descriptor(folder)
        defer { close(directory) }
        let destination = root.appendingPathComponent(folder)
        let from = source.resolvingSymlinksInPath().path + "/"
        guard !(destination.resolvingSymlinksInPath().path + "/").hasPrefix(from) else { throw Issue.inside }
        let suffix = (original as NSString).pathExtension
        // ".env" has no extension, it is all name.
        let stem = suffix.isEmpty ? original : (original as NSString).deletingPathExtension
        var name = original, number = 2, info = stat()
        while fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            name = "\(stem) \(number)" + (suffix.isEmpty ? "" : "." + suffix)
            number += 1
        }
        // Refuses to replace anything that appeared meanwhile.
        try FileManager.default.copyItem(at: source, to: destination.appendingPathComponent(name))
        let path = folder.isEmpty ? name : folder + "/" + name
        return (path, .made(path))
    }

    public func trash(_ path: String) throws -> Step {
        try check(parts(path))
        try present(path)
        return .trashed(path, try recycle(root.appendingPathComponent(path)))
    }

    /// Something made goes to the Trash, because it may have been filled in the meantime.
    public func undo(_ step: Step) throws {
        switch step {
        case .made(let path): _ = try trash(path)
        case .moved(let from, let to): _ = try move(to, to: from)
        case .trashed(let path, let place):
            let (directory, name) = try parent(path)
            defer { close(directory) }
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 else { throw Issue.exists(name) }
            guard lstat(place.path, &info) == 0 else { throw Issue.missing(name) }
            try FileManager.default.moveItem(at: place, to: root.appendingPathComponent(path))
        }
    }

    private func parts(_ path: String) -> [String] { path.split(separator: "/", omittingEmptySubsequences: false).map(String.init).filter { !(path.isEmpty && $0.isEmpty) } }

    private func check(_ parts: [String]) throws {
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) && $0.utf8.count <= 255 }) else { throw Issue.name }
        guard !parts.contains(where: { $0.lowercased() == ".git" }) else { throw Issue.protected }
    }

    private func descriptor(_ folder: String) throws -> Int32 {
        let directory = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard directory >= 0 else { throw failure(root.lastPathComponent) }
        guard !folder.isEmpty else { return directory }
        defer { close(directory) }
        let result = openat(directory, folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard result >= 0 else { throw failure((folder as NSString).lastPathComponent) }
        return result
    }

    private func parent(_ path: String) throws -> (Int32, String) {
        (try descriptor((path as NSString).deletingLastPathComponent), (path as NSString).lastPathComponent)
    }

    private func present(_ path: String) throws {
        let (directory, name) = try parent(path)
        defer { close(directory) }
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure(name) }
    }

    private func failure(_ name: String) -> Error {
        switch errno {
        case EEXIST: return Issue.exists(name)
        case ENOENT: return Issue.missing(name)
        case ENAMETOOLONG, EILSEQ: return Issue.name
        default: return POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
