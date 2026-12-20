import Foundation
import Darwin

/// A UTF-8 snapshot. Keep the original bytes for exact optimistic concurrency checks.
public struct WorktreeEdit: Sendable {
    public static let editLimit = 1024 * 1024
    public enum Failure: Error { case changed, unsupported, invalidText }
    public let root: URL
    public let path: String
    public let text: String
    public let lineEnding: String
    public let mixedEndings: Bool
    public let editable: Bool
    private let original: Data
    private let bom: Bool

    public init(root: URL, path: String) throws {
        let bytes = try WorktreeFiles.readBytes(root: root, path: path, limit: 8 * 1024 * 1024)
        guard !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else { throw WorktreeFiles.ReadError.notText }
        self.init(root: root, path: path, bytes: bytes)
    }

    private init(root: URL, path: String, bytes: Data) {
        self.root = root
        self.path = path
        original = bytes
        bom = bytes.starts(with: [0xef, 0xbb, 0xbf])
        let content = String(decoding: bytes.dropFirst(bom ? 3 : 0), as: UTF8.self)
        let crlf = content.contains("\r\n")
        let rest = crlf ? content.replacingOccurrences(of: "\r\n", with: "") : content
        let cr = rest.utf8.contains(13)
        let mixed = (crlf && cr) || ((crlf || cr) && rest.utf8.contains(10))
        let ending = crlf ? "\r\n" : cr ? "\r" : "\n"
        lineEnding = ending
        mixedEndings = mixed
        text = mixed ? content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : ending == "\n" ? content : content.replacingOccurrences(of: ending, with: "\n")
        editable = bytes.count <= Self.editLimit && !mixed && !path.split(separator: "/").contains(where: {
            $0.lowercased() == ".git" || $0 == "."
        })
    }

    public func matches(_ other: WorktreeEdit) -> Bool { original == other.original }

    /// Keep the parent directory open through replacement. No path component below
    /// the worktree can redirect a save through a symlink.
    public func saving(_ value: String) throws -> WorktreeEdit {
        try saving(value, limit: Self.editLimit)
    }

    func saving(_ value: String, limit: Int) throws -> WorktreeEdit {
        guard editable else { throw Failure.unsupported }
        guard !value.utf8.contains(0) else { throw Failure.invalidText }
        let normalized = value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let body = lineEnding == "\n" ? normalized : normalized.replacingOccurrences(of: "\n", with: lineEnding)
        let bytes = Data(((bom ? "\u{feff}" : "") + body).utf8)
        guard bytes.count <= limit else { throw WorktreeFiles.ReadError.tooLarge }
        let rootFD = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard rootFD >= 0 else { throw posixFailure() }
        defer { close(rootFD) }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let dir = openat(rootFD, parent.isEmpty ? "." : parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard dir >= 0 else { throw posixFailure() }
        defer { close(dir) }
        let source = openat(dir, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard source >= 0 else { throw posixFailure() }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o222 != 0, info.st_uid == geteuid(),
              faccessat(dir, name, W_OK, 0) == 0 else { throw Failure.unsupported }
        guard flock(source, LOCK_EX | LOCK_NB) == 0 else { throw Failure.changed }
        guard info.st_size == original.count else { throw Failure.changed }
        let handle = FileHandle(fileDescriptor: source, closeOnDealloc: false)
        guard try (handle.read(upToCount: original.count + 1) ?? Data()) == original else { throw Failure.changed }

        let temp = ".orkyn-save-" + UUID().uuidString
        let fd = openat(dir, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd); unlinkat(dir, temp, 0) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try output.write(contentsOf: bytes)
        guard fcopyfile(source, fd, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0,
              fchmod(fd, info.st_mode & 0o777) == 0 else { throw posixFailure() }
        try output.synchronize()
        var current = stat()
        guard fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_ino == info.st_ino, current.st_dev == info.st_dev,
              current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw Failure.changed }
        guard renameat(dir, temp, dir, name) == 0 else { throw posixFailure() }
        return WorktreeEdit(root: root, path: path, bytes: bytes)
    }

    private func posixFailure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
