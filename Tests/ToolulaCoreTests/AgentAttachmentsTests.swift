import XCTest
import ImageIO
@testable import ToolulaCore

final class AgentAttachmentsTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pictures (1) \(UUID().uuidString)")

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    static func picture(_ side: Int, noise: Bool = false) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        if noise, let bytes = context.data { arc4random_buf(bytes, side * side * 4) }
        else { context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: side, height: side)) }
        let data = NSMutableData(), output = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return data as Data
    }

    func testStoredPicturesAreBoundedAndTextIsRefused() throws {
        let small = try XCTUnwrap(AgentAttachments.store(Self.picture(20), name: "a [b](c)\n.png", in: folder))
        XCTAssertEqual(small.name, "a bc.png")
        XCTAssertTrue(small.path.hasSuffix(".png"))
        let large = try XCTUnwrap(AgentAttachments.store(Self.picture(2_600, noise: true), name: "", in: folder))
        XCTAssertTrue(large.path.hasSuffix(".jpg"))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: large.path) as CFURL, nil))
        let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(info[kCGImagePropertyPixelWidth] as? Int, AgentAttachments.side)
        XCTAssertNil(try AgentAttachments.store(Data("hello".utf8), name: "x.png", in: folder))
    }

    func testMessagesKeepWordsAndPictures() throws {
        let one = try XCTUnwrap(AgentAttachments.store(Self.picture(20), name: "one.png", in: folder))
        let two = try XCTUnwrap(AgentAttachments.store(Self.picture(20), name: "two.png", in: folder))
        let text = AgentAttachments.join("看这里", [one, two])
        let (words, pictures) = AgentAttachments.split(text + "\n" + one.mark, in: folder)
        XCTAssertEqual(words, "看这里")
        XCTAssertEqual(pictures, [one, two])
        XCTAssertEqual(AgentAttachments.readable(text, in: folder), "看这里 [one.png] [two.png]")
        XCTAssertEqual(AgentAttachments.split(AgentAttachments.join("", [one]), in: folder).pictures, [one])
        XCTAssertEqual(AgentAttachments.join("only words", []), "only words")
    }

    /// Text from a web page or a worker must not make Orkyn read another file.
    func testOnlyOwnPicturesAreRead() throws {
        let own = try XCTUnwrap(AgentAttachments.store(Self.picture(20), name: "own.png", in: folder))
        let outside = folder.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).png")
        try Self.picture(20).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        for path in [outside.path, folder.path + "/../" + outside.lastPathComponent, folder.path + "/notes.png", "/etc/passwd"] {
            let text = "![x](\(path))"
            XCTAssertTrue(AgentAttachments.split(text, in: folder).pictures.isEmpty, path)
            XCTAssertEqual(AgentAttachments.claude(text, in: folder) as? String, text)
            XCTAssertEqual(AgentAttachments.codex(text, in: folder).count, 1)
        }
        // A link in the place of a picture is not followed.
        try FileManager.default.removeItem(atPath: own.path)
        try FileManager.default.createSymbolicLink(atPath: own.path, withDestinationPath: outside.path)
        XCTAssertTrue(AgentAttachments.wire(own.mark, in: folder).pictures.isEmpty)
    }

    func testEveryAgentGetsItsOwnFormat() throws {
        let one = try XCTUnwrap(AgentAttachments.store(Self.picture(20), name: "one.png", in: folder))
        let text = AgentAttachments.join("What is this?", [one]), named = "What is this?\n\n[Image one.png: \(one.path)]"
        let claude = try XCTUnwrap(AgentAttachments.claude(text, in: folder) as? [AgentJSON])
        XCTAssertEqual(claude.map { $0["type"] as? String }, ["text", "image"])
        XCTAssertEqual(claude[0]["text"] as? String, "What is this?\n\n[Image one.png is attached to this message, no need to read it. Its file: \(one.path)]")
        let source = try XCTUnwrap(claude[1]["source"] as? AgentJSON)
        XCTAssertEqual(source["media_type"] as? String, "image/png")
        XCTAssertEqual((source["data"] as? String).flatMap { Data(base64Encoded: $0) }, FileManager.default.contents(atPath: one.path))
        let codex = AgentAttachments.codex(text, in: folder)
        XCTAssertEqual(codex[1]["type"] as? String, "localImage")
        XCTAssertEqual(codex[1]["path"] as? String, one.path)
        XCTAssertEqual(AgentAttachments.acp(text, images: true, in: folder)[1]["mimeType"] as? String, "image/png")
        let blind = AgentAttachments.acp(text, images: false, in: folder)
        XCTAssertEqual(blind.count, 1)
        XCTAssertEqual(blind[0]["text"] as? String, named)
        try FileManager.default.removeItem(atPath: one.path)
        XCTAssertEqual(AgentAttachments.claude(text, in: folder) as? String, "What is this?\n\n[Image one.png: the file no longer exists]")
    }

    func testReferencesStartAtTheRightPlace() {
        func query(_ text: String, _ caret: Int? = nil) -> String? { AgentMention.token(in: text, caret: caret ?? (text as NSString).length)?.query }
        XCTAssertEqual(query("@"), "")
        XCTAssertEqual(query("look at @Sour"), "Sour")
        XCTAssertEqual(query("看看@主页"), "主页")
        XCTAssertEqual(query("😀 @a b", 5), "a")
        XCTAssertNil(query("mail me@example.com"))
        XCTAssertNil(query("@a b"))
        XCTAssertNil(query("no reference"))
        XCTAssertNil(query("", 0))
        XCTAssertEqual(AgentMention.reference("/w/tree/a b/c.swift", root: "/w/tree"), "@\"a b/c.swift\"")
        XCTAssertEqual(AgentMention.reference("/w/trees/c.swift", root: "/w/tree"), "@/w/trees/c.swift")
    }

    /// The CLI may be writing while a picture goes in. Nothing is lost and the order stays.
    func testLargeFramesDoNotBlockTheReader() throws {
        let layout = CorePathLayout(root: folder), store = try ToolulaDatabase(layout: layout), pipe = Pipe()
        let channel = AgentPermissionChannel(sql: store.db, turn: "t", directory: folder.path, writer: pipe.fileHandleForWriting)
        let begin = Date()
        try channel.send(["n": 1, "data": String(repeating: "a", count: 2_000_000)])
        try channel.send(["n": 2])
        try channel.finish()
        XCTAssertLessThan(Date().timeIntervalSince(begin), 1)
        let lines = pipe.fileHandleForReading.readDataToEndOfFile().split(separator: 10)
        XCTAssertEqual(try lines.map { (try JSONSerialization.jsonObject(with: Data($0)) as? AgentJSON)?["n"] as? Int }, [1, 2])
    }
}
