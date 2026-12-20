import AppKit
import XCTest
@testable import ToolulaAI

final class AlbumSweepTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-album-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("trip"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    /// A scene of seeded shapes. `blur` softens it like a shaky second frame.
    private func scene(_ seed: UInt64, blur: Double = 0, shift: CGFloat = 0, size: Int = 900) -> CGImage {
        var rng = seed
        func next() -> CGFloat { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(rng >> 33) / CGFloat(1 << 31) }
        let ctx = CGContext(data: nil, width: size, height: size * 2 / 3, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        for _ in 0..<40 {
            ctx.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 1))
            let rect = CGRect(x: next() * CGFloat(size) + shift, y: next() * CGFloat(size) * 0.66, width: next() * 220 + 20, height: next() * 160 + 20)
            next() > 0.5 ? ctx.fillEllipse(in: rect) : ctx.fill(rect)
        }
        let image = ctx.makeImage()!
        guard blur > 0 else { return image }
        let blurred = CIImage(cgImage: image).clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": blur])
        return CIContext().createCGImage(blurred, from: CIImage(cgImage: image).extent)!
    }

    private func write(_ image: CGImage, _ name: String, taken: String) throws {
        let url = folder.appendingPathComponent(name)
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    func testFindsBurstsKeepsTheSharpestAndUndoes() throws {
        try write(scene(1), "IMG_0001.jpg", taken: "2026:07:01 10:00:00")
        try write(scene(1, blur: 0.5, shift: 5), "IMG_0002.jpg", taken: "2026:07:01 10:00:04")
        try write(scene(2), "IMG_0003.jpg", taken: "2026:07:01 10:01:00")
        try write(scene(3), "IMG_0004.jpg", taken: "2026:07:03 18:00:00")
        // A byte-for-byte copy months later still counts.
        try FileManager.default.copyItem(at: folder.appendingPathComponent("IMG_0004.jpg"),
                                         to: folder.appendingPathComponent("trip/IMG_0004 copy.jpg"))
        try "x".write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        let report = AlbumSweep.scan(AlbumSettings(folder: folder.path))
        XCTAssertEqual(report.scanned, 5)
        XCTAssertEqual(report.groups.count, 2, report.groups.map { $0.keep.url.lastPathComponent }.description)
        let burst = try XCTUnwrap(report.groups.first { !$0.identical })
        XCTAssertEqual(burst.keep.url.lastPathComponent, "IMG_0001.jpg")
        XCTAssertEqual(burst.others.map(\.url.lastPathComponent), ["IMG_0002.jpg"])
        XCTAssertTrue(report.groups.contains { $0.identical })
        XCTAssertEqual(report.removable, 2)

        let moves = try AlbumSweep.tidy(report.groups, folder: folder)
        XCTAssertEqual(moves.count, 2)
        XCTAssertTrue(moves.allSatisfy { $0.to.contains("/\(AlbumSweep.holdingFolder)/") })
        XCTAssertEqual(AlbumSweep.scan(AlbumSettings(folder: folder.path)).groups, [], "The holding folder is never rescanned")
        XCTAssertEqual(AlbumSweep.undo(moves), 2)
        XCTAssertEqual(AlbumSweep.scan(AlbumSettings(folder: folder.path)).removable, 2)
    }

    func testSharpnessPrefersDetail() {
        XCTAssertGreaterThan(AlbumSweep.sharpness(scene(5)), AlbumSweep.sharpness(scene(5, blur: 0.5)))
        XCTAssertGreaterThan(AlbumSweep.sharpness(scene(5, blur: 0.5)), AlbumSweep.sharpness(scene(5, blur: 4)))
    }

    func testTidyRefusesFilesOutsideTheFolder() throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-outside-\(UUID()).jpg")
        try Data("x".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let stray = AlbumPhoto(url: outside, taken: Date(), pixels: 1, sharpness: 0, digest: "")
        let group = AlbumGroup(keep: stray, others: [stray], identical: true)
        XCTAssertEqual(try AlbumSweep.tidy([group], folder: folder), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }
}
