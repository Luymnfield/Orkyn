import CryptoKit
import Foundation
import ImageIO
import ToolulaCore
import Vision

/// The manta's folder. Everything it reads or moves stays inside it.
struct AlbumSettings: Codable, Equatable {
    var folder: String
    /// Near-duplicates must be this close in capture time.
    var windowMinutes: Int = 10
    /// Vision feature-print distance. Lower is stricter.
    var threshold: Float = AlbumSweep.standard
    /// The last tidy, so it can be undone after a relaunch.
    var lastMoves: [AlbumMove]?
}

struct AlbumPhoto: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let taken: Date
    let pixels: Int
    let sharpness: Double
    let digest: String
}

struct AlbumGroup: Identifiable, Hashable {
    var id: String { keep.id }
    var keep: AlbumPhoto
    var others: [AlbumPhoto]
    var identical: Bool
}

struct AlbumReport: Equatable {
    var scanned: Int
    var groups: [AlbumGroup]
    var skipped: Int
    var removable: Int { groups.reduce(0) { $0 + $1.others.count } }
    var bytes: Int64
}

/// A record of one tidy so it can be undone file by file.
struct AlbumMove: Codable, Equatable {
    var from: String
    var to: String
}

/// Local-only duplicate finder: Vision feature prints, a sharpness score, never a network call.
enum AlbumSweep {
    static let holdingFolder = "Orkyn 待整理"
    static let extensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "dng", "arw", "cr3", "nef", "raf"]
    static let limit = 3000
    static let standard: Float = 0.28

    static func files(in folder: URL) -> [URL] {
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var found: [URL] = []
        for case let url as URL in walk {
            if url.lastPathComponent == holdingFolder { walk.skipDescendants(); continue }
            if extensions.contains(url.pathExtension.lowercased()) { found.append(url) }
            if found.count >= limit { break }
        }
        return found.sorted { $0.path < $1.path }
    }

    static func scan(_ settings: AlbumSettings, progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) -> AlbumReport {
        let urls = files(in: URL(fileURLWithPath: settings.folder, isDirectory: true))
        var photos: [(AlbumPhoto, VNFeaturePrintObservation?)] = []
        var skipped = 0
        for (index, url) in urls.enumerated() {
            if let item = analyze(url) { photos.append(item) } else { skipped += 1 }
            progress(index + 1, urls.count)
        }
        photos.sort { $0.0.taken < $1.0.taken }

        // Union-find over neighbours in time. Byte-identical files match at any distance in time.
        var parent = Array(photos.indices)
        func root(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        func join(_ a: Int, _ b: Int) { parent[root(a)] = root(b) }
        var byDigest: [String: Int] = [:]
        let window = TimeInterval(settings.windowMinutes * 60)
        for i in photos.indices {
            if let twin = byDigest[photos[i].0.digest] { join(i, twin) } else { byDigest[photos[i].0.digest] = i }
            guard let print = photos[i].1 else { continue }
            var j = i + 1
            while j < photos.count, photos[j].0.taken.timeIntervalSince(photos[i].0.taken) <= window {
                var d: Float = .infinity
                if let other = photos[j].1, (try? print.computeDistance(&d, to: other)) != nil, d <= settings.threshold { join(i, j) }
                j += 1
            }
        }
        var clusters: [Int: [AlbumPhoto]] = [:]
        for i in photos.indices { clusters[root(i), default: []].append(photos[i].0) }
        let groups = clusters.values.filter { $0.count > 1 }.map { members -> AlbumGroup in
            let ranked = members.sorted { ($0.sharpness, $0.pixels, $1.url.path) > ($1.sharpness, $1.pixels, $0.url.path) }
            return AlbumGroup(keep: ranked[0], others: Array(ranked.dropFirst()),
                              identical: Set(members.map(\.digest)).count == 1)
        }.sorted { $0.keep.taken < $1.keep.taken }
        let bytes = groups.flatMap(\.others).reduce(Int64(0)) { total, photo in
            total + Int64((try? photo.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return AlbumReport(scanned: photos.count, groups: groups, skipped: skipped, bytes: bytes)
    }

    static func analyze(_ url: URL) -> (AlbumPhoto, VNFeaturePrintObservation?)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 512
              ] as CFDictionary),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = props[kCGImagePropertyPixelWidth] as? Int ?? thumb.width
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? thumb.height
        let request = VNGenerateImageFeaturePrintRequest()
        try? VNImageRequestHandler(cgImage: thumb).perform([request])
        let photo = AlbumPhoto(url: url, taken: captureDate(props) ?? modified(url), pixels: width * height,
                               sharpness: sharpness(thumb),
                               digest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        return (photo, request.results?.first)
    }

    static func captureDate(_ props: [CFString: Any]) -> Date? {
        guard let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return format.date(from: text)
    }

    static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// Variance of a 4-neighbour Laplacian on a 256px grey copy. Higher is sharper.
    static func sharpness(_ image: CGImage) -> Double {
        let side = 256
        var grey = [UInt8](repeating: 0, count: side * side)
        guard let context = CGContext(data: &grey, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return 0 }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var sum = 0.0, squares = 0.0
        for y in 1..<(side - 1) {
            for x in 1..<(side - 1) {
                let i = y * side + x
                let value = 4 * Double(grey[i]) - Double(grey[i - 1]) - Double(grey[i + 1]) - Double(grey[i - side]) - Double(grey[i + side])
                sum += value
                squares += value * value
            }
        }
        let n = Double((side - 2) * (side - 2))
        return squares / n - (sum / n) * (sum / n)
    }

    /// Moves the non-keepers into the holding folder. Nothing is deleted; the returned moves undo it.
    static func tidy(_ groups: [AlbumGroup], folder: URL, stamp: Date = Date()) throws -> [AlbumMove] {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HHmm"
        let target = folder.appendingPathComponent(holdingFolder, isDirectory: true)
            .appendingPathComponent(format.string(from: stamp), isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let root = folder.standardizedFileURL.path + "/"
        var moves: [AlbumMove] = []
        for photo in groups.flatMap(\.others) {
            let from = photo.url.standardizedFileURL
            guard from.path.hasPrefix(root), FileManager.default.fileExists(atPath: from.path) else { continue }
            var to = target.appendingPathComponent(from.lastPathComponent)
            var n = 2
            while FileManager.default.fileExists(atPath: to.path) {
                to = target.appendingPathComponent("\(from.deletingPathExtension().lastPathComponent) \(n).\(from.pathExtension)")
                n += 1
            }
            try FileManager.default.moveItem(at: from, to: to)
            moves.append(AlbumMove(from: from.path, to: to.path))
        }
        let manifest = target.appendingPathComponent("moves.json")
        try JSONEncoder().encode(moves).write(to: manifest)
        return moves
    }

    /// Puts files back where they were. Skips any whose old place is taken.
    @discardableResult
    static func undo(_ moves: [AlbumMove]) -> Int {
        var restored = 0
        for move in moves where !FileManager.default.fileExists(atPath: move.from) {
            if (try? FileManager.default.moveItem(atPath: move.to, toPath: move.from)) != nil { restored += 1 }
        }
        return restored
    }
}
