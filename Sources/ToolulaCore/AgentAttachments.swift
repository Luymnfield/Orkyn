import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures in a message to an agent. They stay in the message text as `![name](/path)`, so queueing, steering,
/// retrying and handing off carry them along. Only Orkyn's own copies count: text from elsewhere can not make
/// Orkyn read and send another file.
public enum AgentAttachments {
    public struct Picture: Equatable, Hashable, Identifiable, Sendable {
        public let name: String
        public let path: String
        public var id: String { path }
        public var mark: String { "![\(name)](\(path))" }
        var mime: String { path.hasSuffix(".png") ? "image/png" : "image/jpeg" }
    }

    public static var folder: URL {
        CorePathLayout.default.root.appendingPathComponent("Attachments/Agent", isDirectory: true)
    }
    /// Models scale larger pictures down anyway.
    static let side = 2_000
    /// Base64 in one line. The reader accepts 16 MB, and Claude repeats what it was sent.
    static let budget = 8 * 1024 * 1024
    public static let limit = 10

    // MARK: Storing

    /// Copies a picture without its metadata, such as the place where it was taken. Nil when it is not a picture.
    public static func store(_ data: Data, name: String, in folder: URL = folder) throws -> Picture? {
        try CGImageSourceCreateWithData(data as CFData, nil).flatMap { try store($0, name: name, in: folder) }
    }

    public static func store(contentsOf url: URL, in folder: URL = folder) throws -> Picture? {
        try CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { try store($0, name: url.lastPathComponent, in: folder) }
    }

    private static func store(_ source: CGImageSource, name: String, in folder: URL) throws -> Picture? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary
        guard CGImageSourceGetCount(source) > 0, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        func encode(_ type: UTType) -> Data? {
            let data = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            return CGImageDestinationFinalize(output) ? data as Data : nil
        }
        // Text in screenshots stays sharp. Photos would be many times larger that way.
        var kind = "png"
        guard var data = encode(.png) else { return nil }
        if data.count > 1024 * 1024, let smaller = encode(.jpeg) { data = smaller; kind = "jpg" }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(UUID().uuidString).\(kind)")
        try data.write(to: file, options: .atomic)
        let label = String(name.filter { !"[]()\n\r".contains($0) }.prefix(80))
        return Picture(name: label.isEmpty ? file.lastPathComponent : label, path: file.path)
    }

    // MARK: Message text

    /// The words and the pictures of a message.
    public static func split(_ text: String, in folder: URL = folder) -> (words: String, pictures: [Picture]) {
        guard text.contains("![") else { return (text, []) }
        let pattern = #"!\[([^\]\n]*)\]\(("# + NSRegularExpression.escapedPattern(for: folder.path) + #"/[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}\.(?:png|jpg))\)"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return (text, []) }
        let whole = text as NSString
        let found = expression.matches(in: text, range: NSRange(location: 0, length: whole.length))
        guard !found.isEmpty else { return (text, []) }
        var pictures: [Picture] = []
        for match in found {
            let picture = Picture(name: whole.substring(with: match.range(at: 1)), path: whole.substring(with: match.range(at: 2)))
            if !pictures.contains(where: { $0.path == picture.path }) { pictures.append(picture) }
        }
        let words = NSMutableString(string: text)
        for match in found.reversed() { words.deleteCharacters(in: match.range) }
        return ((words as String).trimmingCharacters(in: .whitespacesAndNewlines), pictures)
    }

    public static func join(_ words: String, _ pictures: [Picture]) -> String {
        let marks = pictures.map(\.mark).joined(separator: "\n")
        return words.isEmpty || marks.isEmpty ? words + marks : words + "\n\n" + marks
    }

    /// One line for titles and lists: names instead of paths.
    public static func readable(_ text: String, in folder: URL = folder) -> String {
        let (words, pictures) = split(text, in: folder)
        return pictures.isEmpty ? text : ([words] + pictures.map { "[\($0.name)]" }).filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: What the CLIs get

    /// The text names the files, so that an agent can also copy them into the project or open them by itself.
    static func wire(_ text: String, attached: Bool = true, in folder: URL) -> (text: String, pictures: [(picture: Picture, data: Data)]) {
        let (words, pictures) = split(text, in: folder)
        guard !pictures.isEmpty else { return (text, []) }
        var lines: [String] = [], sent: [(Picture, Data)] = [], total = 0
        for picture in pictures {
            var info = stat()
            guard lstat(picture.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                lines.append("[Image \(picture.name): the file no longer exists]")
                continue
            }
            guard attached, total + Int(info.st_size) <= budget, let data = FileManager.default.contents(atPath: picture.path) else {
                lines.append("[Image \(picture.name): \(picture.path)]")
                continue
            }
            // Otherwise agents open the file to see what they already have.
            lines.append("[Image \(picture.name) is attached to this message, no need to read it. Its file: \(picture.path)]")
            total += data.count
            sent.append((picture, data))
        }
        return ((words.isEmpty ? [] : [words, ""]).joined(separator: "\n") + (words.isEmpty ? "" : "\n") + lines.joined(separator: "\n"), sent)
    }

    /// A plain string without pictures, as before.
    static func claude(_ text: String, in folder: URL = folder) -> Any {
        let message = wire(text, in: folder)
        guard !message.pictures.isEmpty else { return message.text }
        return [["type": "text", "text": message.text]] + message.pictures.map { item -> AgentJSON in
            ["type": "image", "source": ["type": "base64", "media_type": item.picture.mime, "data": item.data.base64EncodedString()]]
        }
    }

    static func codex(_ text: String, in folder: URL = folder) -> [AgentJSON] {
        let message = wire(text, in: folder)
        return [["type": "text", "text": message.text]] + message.pictures.map { ["type": "localImage", "path": $0.picture.path] }
    }

    static func acp(_ text: String, images: Bool, in folder: URL = folder) -> [AgentJSON] {
        let message = wire(text, attached: images, in: folder)
        return [["type": "text", "text": message.text]] + message.pictures.map {
            ["type": "image", "mimeType": $0.picture.mime, "data": $0.data.base64EncodedString()]
        }
    }
}

/// `@file` in a message.
public enum AgentMention {
    /// The reference the caret is in: its range including the `@` or `#`, and what was typed after it.
    public static func token(in text: String, caret: Int, mark: Character = "@") -> (range: NSRange, query: String)? {
        guard let sign = mark.utf16.first else { return nil }
        let whole = text as NSString
        guard caret > 0, caret <= whole.length else { return nil }
        var start = caret
        while start > 0 {
            start -= 1
            let c = whole.character(at: start)
            if c == sign {
                // Not in an address such as name@example.com. Chinese text has no space before it.
                if start > 0, let before = UnicodeScalar(whole.character(at: start - 1)),
                   before.isASCII, CharacterSet.alphanumerics.contains(before) || "._-/#&=?".unicodeScalars.contains(before) { return nil }
                return (NSRange(location: start, length: caret - start), whole.substring(with: NSRange(location: start + 1, length: caret - start - 1)))
            }
            if let scalar = UnicodeScalar(c), CharacterSet.whitespacesAndNewlines.contains(scalar) { return nil }
        }
        return nil
    }

    /// Relative inside the workspace. Quotes keep a path with spaces together.
    public static func reference(_ path: String, root: String? = nil) -> String {
        var path = path
        if let root {
            let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path, base = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            if file.hasPrefix(base + "/") { path = String(file.dropFirst(base.count + 1)) }
        }
        return path.contains(where: \.isWhitespace) ? "@\"\(path)\"" : "@" + path
    }
}
