import AppKit
import AVFoundation
import Network
import ToolulaCore
import WebKit

/// Page pictures and finished videos for a position. Everything is written to the position's own folder.
@MainActor
enum PositionStudio {
    struct Failure: LocalizedError { let errorDescription: String?; init(_ text: String) { errorDescription = text } }
    static let names: Set<String> = ["job_capture", "job_image", "job_video"]

    static func tools() -> [[String: Any]] {
        func tool(_ name: String, _ text: String, _ properties: [String: Any], _ required: [String]) -> [String: Any] {
            ["name": name, "description": text, "inputSchema": ["type": "object", "properties": properties, "required": required] as [String: Any]]
        }
        let string = ["type": "string"]
        let scene: [String: Any] = ["type": "object", "required": ["headline"], "properties": [
            "headline": ["type": "string", "description": "At most 70 characters"], "subtitle": ["type": "string", "description": "At most 140 characters"],
            "image": ["type": "string", "description": "PNG or JPEG file name in your folder, or the path generate_image returned"], "seconds": ["type": "number", "description": "2 to 12, default 4"]]]
        return [
            tool("job_capture", "Save a picture of a web page on one of the allowed addresses. Returns the picture.",
                 ["url": string, "file": ["type": "string", "description": "Such as home.png"], "phone": ["type": "boolean", "description": "Narrow layout, for upright videos"],
                  "scroll": ["type": "integer", "description": "Points to scroll down first"]], ["url", "file"]),
            tool("job_image", "Make one finished picture for a post: a headline, an optional subtitle, and a picture below. Returns it.",
                 ["file": ["type": "string", "description": "Such as card.jpg"], "headline": ["type": "string", "description": "At most 70 characters"], "subtitle": ["type": "string", "description": "At most 140 characters"],
                  "image": ["type": "string", "description": "PNG or JPEG file name in your folder, or the path generate_image returned"], "square": ["type": "boolean", "description": "1080x1080 instead of 1600x900"],
                  "color": ["type": "string", "description": "Accent colour such as #2F5BB7"]], ["file", "headline"]),
            tool("job_video", "Make a finished MP4 video from scenes, and an overview picture with the same name (.jpg). There is no voice, so the text must carry the message.",
                 ["file": ["type": "string", "description": "Such as intro.mp4"], "upright": ["type": "boolean", "description": "1080x1920 instead of 1920x1080"],
                  "scenes": ["type": "array", "minItems": 1, "maxItems": 12, "items": scene] as [String: Any],
                  "music": ["type": "string", "description": "Path that generate_music returned"], "color": ["type": "string", "description": "Accent colour such as #2F5BB7"]], ["file", "scenes"]),
        ]
    }

    /// `folder` belongs to the position whose shift is running.
    static func run(_ name: String, _ a: [String: Any], position: Position, folder: URL) async throws -> [[String: Any]] {
        func file(_ suffixes: [String]) throws -> URL {
            let text = a["file"] as? String ?? ""
            guard text.range(of: #"^[A-Za-z0-9_-]{1,60}\.[a-z0-9]{3,4}\z"#, options: .regularExpression) != nil, suffixes.contains((text as NSString).pathExtension) else {
                throw Failure("file must be a plain name ending in \(suffixes.joined(separator: " or ")).")
            }
            let url = folder.appendingPathComponent(text)
            if let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType, type != .typeRegular { throw Failure("\(text) cannot be replaced.") }
            return url
        }
        func picture(_ url: URL) -> [[String: Any]] {
            guard let image = NSImage(contentsOf: url), let small = scaled(image, 900) else { return [] }
            return [["type": "image", "data": small.base64EncodedString(), "mimeType": "image/jpeg"]]
        }
        if name == "job_capture" {
            let target = try file(["png"])
            guard let text = a["url"] as? String, let url = URL(string: text), url.scheme == "https", Positions.addresses(text, position) == nil else {
                throw Failure("Only https pages on the allowed addresses can be captured: \(position.links.isEmpty ? "none are set" : position.links)")
            }
            let phone = a["phone"] as? Bool ?? false
            try await PageCamera().shoot(url, size: phone ? CGSize(width: 430, height: 800) : CGSize(width: 1280, height: 800),
                                         scroll: (a["scroll"] as? NSNumber)?.intValue ?? 0, allowed: { Positions.addresses($0.absoluteString, position) == nil }).write(to: target)
            return [["type": "text", "text": "Saved \(target.lastPathComponent)."]] + picture(target)
        }
        let made = ImageStore.shared.items.map(\.path)
        func scene(_ raw: [String: Any]) throws -> VideoMaker.Scene {
            let headline = (raw["headline"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), subtitle = raw["subtitle"] as? String ?? ""
            guard !headline.isEmpty, headline.count <= 70, subtitle.count <= 140 else { throw Failure("Each scene needs a headline of at most 70 characters; a subtitle has at most 140.") }
            var image: CGImage?
            if let name = raw["image"] as? String, !name.isEmpty {
                let url = name.hasPrefix("/") ? URL(fileURLWithPath: name) : folder.appendingPathComponent(name)
                let own = url.deletingLastPathComponent().resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path && url.resolvingSymlinksInPath().lastPathComponent == url.lastPathComponent
                guard own || made.contains(url.path), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let loaded = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2600, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else {
                    throw Failure("This picture is not in your folder: \(name)")
                }
                image = loaded
            }
            return VideoMaker.Scene(headline: headline, subtitle: subtitle, image: image, seconds: min(max((raw["seconds"] as? NSNumber)?.doubleValue ?? 4, 2), 12))
        }
        if name == "job_image" {
            let target = try file(["jpg"])
            // That name belongs to the overview the checker looks at.
            guard !FileManager.default.fileExists(atPath: target.deletingPathExtension().appendingPathExtension("mp4").path) else { throw Failure("Choose another name. \(target.lastPathComponent) is the overview of a video.") }
            let maker = VideoMaker(scenes: [try scene(a)], size: a["square"] as? Bool == true ? CGSize(width: 1080, height: 1080) : CGSize(width: 1600, height: 900), accent: VideoMaker.color(a["color"] as? String), music: nil)
            try maker.picture().write(to: target, options: .atomic)
            return [["type": "text", "text": "Saved \(target.lastPathComponent)."]] + picture(target)
        }
        let target = try file(["mp4"]), scenes = try (a["scenes"] as? [[String: Any]] ?? []).map(scene)
        guard (1...12).contains(scenes.count) else { throw Failure("Give 1 to 12 scenes.") }
        var music: URL?
        if let path = a["music"] as? String, !path.isEmpty {
            guard MusicStore.shared.items.contains(where: { $0.path == path }) else { throw Failure("music must be the path that generate_music returned.") }
            music = URL(fileURLWithPath: path)
        }
        let maker = VideoMaker(scenes: scenes, size: a["upright"] as? Bool == true ? CGSize(width: 1080, height: 1920) : CGSize(width: 1920, height: 1080), accent: VideoMaker.color(a["color"] as? String), music: music)
        let sheet = target.deletingPathExtension().appendingPathExtension("jpg")
        try await Task.detached(priority: .userInitiated) { try await maker.write(target, sheet: sheet) }.value
        return [["type": "text", "text": "Saved \(target.lastPathComponent), \(Int(scenes.map(\.seconds).reduce(0, +))) seconds, and its overview \(sheet.lastPathComponent)."]] + picture(sheet)
    }

    private static func scaled(_ image: NSImage, _ side: CGFloat) -> Data? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = min(1, side / CGFloat(max(source.width, source.height)))
        let w = max(1, Int(CGFloat(source.width) * scale)), h = max(1, Int(CGFloat(source.height) * scale))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(.white); context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) }
    }
}

/// Loads one page without the user's cookies and leaves the allowed addresses never.
@MainActor
private final class PageCamera: NSObject, WKNavigationDelegate {
    private var allowed: (URL) -> Bool = { _ in false }
    private var loaded: CheckedContinuation<Void, Error>?

    func shoot(_ url: URL, size: CGSize, scroll: Int, allowed: @escaping (URL) -> Bool) async throws -> Data {
        self.allowed = allowed
        let setup = WKWebViewConfiguration()
        setup.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: setup)
        // Pages lay out and paint only inside a window. This one is never shown.
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: size.width, height: size.height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.navigationDelegate = self
        defer { view.stopLoading(); view.navigationDelegate = nil; window.close() }
        let limit = Task { try await Task.sleep(for: .seconds(30)); finish(.failure(PositionStudio.Failure("The page took too long."))) }
        defer { limit.cancel() }
        try await withCheckedThrowingContinuation { loaded = $0; view.load(URLRequest(url: url)) }
        try await Task.sleep(for: .seconds(2))
        // Consent and cookie bars cover the product. They are only hidden, nothing is accepted.
        _ = try? await view.evaluateJavaScript("""
            for (const e of document.querySelectorAll('body *')) { const p = getComputedStyle(e).position;
              if ((p === 'fixed' || p === 'sticky') && /cookie|consent|analytics|datenschutz/i.test(e.innerText || '')) e.style.setProperty('display', 'none', 'important'); }
            const y = \(max(0, min(scroll, 20_000)));
            // Some pages scroll an inner area instead of the window.
            const inner = [...document.querySelectorAll('body *')].filter(e => e.scrollHeight > e.clientHeight + 40 && e.clientHeight > innerHeight / 2 && /auto|scroll/.test(getComputedStyle(e).overflowY))
              .sort((a, b) => b.clientHeight * b.clientWidth - a.clientHeight * a.clientWidth)[0];
            window.scrollTo({top: y, behavior: 'instant'});
            if (inner && window.scrollY < y) inner.scrollTo({top: y, behavior: 'instant'});
            0
            """)
        try await Task.sleep(for: .milliseconds(500))
        let image = try await view.takeSnapshot(configuration: nil)
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { throw PositionStudio.Failure("The page could not be captured.") }
        return png
    }

    private func finish(_ result: Result<Void, Error>) { loaded?.resume(with: result); loaded = nil }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame != false else { return .allow }
        guard let url = action.request.url, url.scheme == "https", allowed(url) else {
            finish(.failure(PositionStudio.Failure("The page leads to an address that is not allowed.")))
            return .cancel
        }
        return .allow
    }
}

/// Draws scenes and writes H.264 with optional music.
struct VideoMaker: @unchecked Sendable {
    struct Scene: @unchecked Sendable { let headline: String, subtitle: String, image: CGImage?, seconds: Double }
    let scenes: [Scene]
    let size: CGSize
    let accent: CGColor
    let music: URL?
    private var upright: Bool { size.height > size.width }
    private static let rate: Int32 = 30

    static func color(_ hex: String?) -> CGColor {
        let text = (hex ?? "").replacingOccurrences(of: "#", with: "")
        let value = text.count == 6 ? UInt32(text, radix: 16) ?? 0x2F5BB7 : 0x2F5BB7
        return CGColor(srgbRed: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    /// Largest size at which the text fits the box.
    private func text(_ string: String, _ font: String, _ largest: CGFloat, _ color: CGColor, _ box: CGSize) -> (CTFramesetter, CGSize) {
        var size = largest
        while true {
            var align = CTTextAlignment.center
            let style = withUnsafeBytes(of: &align) { CTParagraphStyleCreate([CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: $0.baseAddress!)], 1) }
            let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(font as CFString, size, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color, NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style]))
            let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, CGSize(width: box.width, height: .greatestFiniteMagnitude), nil)
            if fit.height <= box.height || size < 24 { return (setter, fit) }
            size -= 4
        }
    }

    func draw(_ scene: Scene, _ progress: Double, in c: CGContext) {
        let w = size.width, h = size.height, margin = w * 0.07
        c.setFillColor(CGColor(srgbRed: 0.965, green: 0.97, blue: 0.98, alpha: 1)); c.fill(CGRect(origin: .zero, size: size))
        c.setFillColor(accent); c.fill(CGRect(x: 0, y: h - 14, width: w, height: 14))
        let ink = CGColor(srgbRed: 0.09, green: 0.1, blue: 0.13, alpha: 1), soft = CGColor(srgbRed: 0.3, green: 0.33, blue: 0.39, alpha: 1)
        let area = CGSize(width: w - 2 * margin, height: h * (scene.image == nil ? 0.4 : 0.17))
        let (head, headSize) = text(scene.headline, "HelveticaNeue-Bold", upright ? 92 : 84, ink, area)
        let (sub, subSize) = text(scene.subtitle.isEmpty ? " " : scene.subtitle, "HelveticaNeue", upright ? 50 : 44, soft, CGSize(width: area.width, height: h * 0.13))
        func put(_ setter: CTFramesetter, _ height: CGFloat, top: CGFloat) {
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: CGRect(x: margin, y: top - height - 8, width: area.width, height: height + 8), transform: nil), nil), c)
        }
        let gap = h * 0.02, block = headSize.height + gap + subSize.height
        // Shorts cover the lowest part with their own buttons.
        let bottom = upright ? h * 0.16 : h * 0.06
        let top = scene.image == nil ? (h + block) / 2 : h - h * 0.07
        put(head, headSize.height, top: top)
        put(sub, subSize.height, top: top - headSize.height - gap)
        guard let image = scene.image else { return }
        let room = CGRect(x: margin, y: bottom, width: area.width, height: top - block - gap * 2 - bottom)
        let scale = min(room.width / CGFloat(image.width), room.height / CGFloat(image.height)) * (0.965 + 0.035 * progress)
        let box = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        let rect = CGRect(x: room.midX - box.width / 2, y: room.midY - box.height / 2, width: box.width, height: box.height)
        let shape = CGPath(roundedRect: rect, cornerWidth: 22, cornerHeight: 22, transform: nil)
        c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -10), blur: 40, color: CGColor(gray: 0, alpha: 0.22)); c.setFillColor(.white); c.addPath(shape); c.fillPath(); c.restoreGState()
        c.saveGState(); c.addPath(shape); c.clip(); c.interpolationQuality = .high; c.draw(image, in: rect); c.restoreGState()
    }

    private func context(_ data: UnsafeMutableRawPointer?, _ row: Int, _ size: CGSize) -> CGContext? {
        CGContext(data: data, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: row, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    func write(_ target: URL, sheet: URL) async throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-video-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let silent = work.appendingPathComponent("silent.mp4")
        try await film(silent)
        var result = silent
        if let music {
            result = work.appendingPathComponent("music.mp4")
            try await score(silent, music, result)
        }
        try overview().write(to: sheet, options: .atomic)
        // Replaces an earlier version only when the new one is complete.
        _ = try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: result, to: target)
    }

    private func film(_ file: URL) async throws {
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
                                                                         AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000]])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                                                                                             kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? PositionStudio.Failure("The video could not be started.") }
        writer.startSession(atSourceTime: .zero)
        var frame: Int64 = 0
        for (number, scene) in scenes.enumerated() {
            let count = Int(scene.seconds * Double(Self.rate)), fade = 9
            for index in 0..<count {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw writer.error ?? PositionStudio.Failure("The video could not be written.") }
                    try await Task.sleep(for: .milliseconds(3))
                }
                try autoreleasepool {
                    var buffer: CVPixelBuffer?
                    guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw PositionStudio.Failure("Not enough memory for the video.") }
                    CVPixelBufferLockBaseAddress(buffer, [])
                    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                    guard let c = context(CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetBytesPerRow(buffer), size) else { throw PositionStudio.Failure("The picture could not be drawn.") }
                    draw(scene, Double(index) / Double(count), in: c)
                    if number > 0, index < fade {
                        c.setFillColor(CGColor(srgbRed: 0.965, green: 0.97, blue: 0.98, alpha: 1 - CGFloat(index) / CGFloat(fade))); c.fill(CGRect(origin: .zero, size: size))
                    }
                    guard adaptor.append(buffer, withPresentationTime: CMTime(value: frame, timescale: Self.rate)) else { throw writer.error ?? PositionStudio.Failure("The video could not be written.") }
                }
                frame += 1
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? PositionStudio.Failure("The video could not be finished.") }
    }

    private func score(_ video: URL, _ audio: URL, _ target: URL) async throws {
        let mix = AVMutableComposition(), film = AVURLAsset(url: video), song = AVURLAsset(url: audio)
        let length = try await film.load(.duration)
        guard let picture = try await film.loadTracks(withMediaType: .video).first, let sound = try await song.loadTracks(withMediaType: .audio).first,
              let a = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let b = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let export = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetHighestQuality) else { throw PositionStudio.Failure("The music could not be added.") }
        try a.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: picture, at: .zero)
        let part = try await CMTimeMinimum(length, song.load(.duration))
        try b.insertTimeRange(CMTimeRange(start: .zero, duration: part), of: sound, at: .zero)
        let volume = AVMutableAudioMixInputParameters(track: b), end = CMTime(seconds: 1.5, preferredTimescale: 600)
        volume.setVolume(0.8, at: .zero)
        if part > end { volume.setVolumeRamp(fromStartVolume: 0.8, toEndVolume: 0, timeRange: CMTimeRange(start: part - end, duration: end)) }
        let sounds = AVMutableAudioMix()
        sounds.inputParameters = [volume]
        export.audioMix = sounds
        export.outputURL = target
        export.outputFileType = .mp4
        await export.export()
        guard export.status == .completed else { throw export.error ?? PositionStudio.Failure("The music could not be added.") }
    }

    func picture() throws -> Data {
        guard let scene = scenes.first, let c = context(nil, 0, size) else { throw PositionStudio.Failure("The picture could not be drawn.") }
        draw(scene, 1, in: c)
        guard let image = c.makeImage(), let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.92]) else { throw PositionStudio.Failure("The picture could not be saved.") }
        return data
    }

    /// All scenes on one picture, for the writer, the checker and the owner.
    private func overview() throws -> Data {
        let columns = upright ? min(scenes.count, 4) : min(scenes.count, 3), rows = (scenes.count + columns - 1) / columns
        let scale = (upright ? 360 : 640) / size.width, cell = CGSize(width: size.width * scale, height: size.height * scale), gap: CGFloat = 12
        let full = CGSize(width: CGFloat(columns) * (cell.width + gap) + gap, height: CGFloat(rows) * (cell.height + gap) + gap)
        guard let c = context(nil, 0, full) else { throw PositionStudio.Failure("The overview could not be drawn.") }
        c.setFillColor(CGColor(gray: 0.25, alpha: 1)); c.fill(CGRect(origin: .zero, size: full))
        for (n, scene) in scenes.enumerated() {
            c.saveGState()
            c.translateBy(x: gap + CGFloat(n % columns) * (cell.width + gap), y: full.height - CGFloat(n / columns + 1) * (cell.height + gap))
            c.scaleBy(x: scale, y: scale)
            c.clip(to: CGRect(origin: .zero, size: size))
            draw(scene, 1, in: c)
            c.restoreGState()
        }
        guard let image = c.makeImage(), let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { throw PositionStudio.Failure("The overview could not be saved.") }
        return data
    }
}

/// Google's sign-in for desktop apps: the browser returns to a port of this Mac that is open only meanwhile.
@MainActor
enum GoogleSignIn {
    static func run(_ keys: GoogleKeys, for scopes: [String] = GoogleKeys.scopes) async throws -> GoogleKeys {
        func random() -> String { Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString().filter { $0.isLetter || $0.isNumber } + "abcdefgh" }
        let state = random(), verifier = random() + random()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let (events, feed) = AsyncThrowingStream<String, Error>.makeStream()
        listener.stateUpdateHandler = { change in
            if case .ready = change { feed.yield("ready") }
            if case .failed(let error) = change { feed.finish(throwing: error) }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? ""
                let ours = answer(line, state: state) != nil
                let page = "<meta charset=utf-8><title>Orkyn</title><body style='font:17px sans-serif;margin:80px'>" + (ours ? "Orkyn: OK. You can close this page." : "Not found")
                connection.send(content: Data("HTTP/1.1 \(ours ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)".utf8),
                                completion: .contentProcessed { _ in connection.cancel() })
                if ours { feed.yield(line) }
            }
        }
        listener.start(queue: .main)
        let limit = Task { try await Task.sleep(for: .seconds(300)); feed.finish(throwing: PositionStudio.Failure(String(localized: "登录超时，请再试一次。"))) }
        defer { limit.cancel() }
        var redirect = ""
        for try await event in events {
            if event == "ready" {
                redirect = "http://127.0.0.1:\(listener.port?.rawValue ?? 0)"
                NSWorkspace.shared.open(GoogleAccount(keys: keys, scopes: scopes).signInPage(redirect: redirect, state: state, verifier: verifier))
                continue
            }
            guard let code = answer(event, state: state) else { continue }
            guard !code.isEmpty else { throw PositionStudio.Failure(String(localized: "你没有允许访问，Google 没有连接。")) }
            let back = redirect
            return try await Task.detached { try GoogleAccount(keys: keys, scopes: scopes).finish(code: code, redirect: back, verifier: verifier) }.value
        }
        throw CancellationError()
    }

    /// The code, empty if the user declined, nil if the request is not Google's answer to this sign-in.
    nonisolated static func answer(_ line: String, state: String) -> String? {
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", let items = URLComponents(string: "http://127.0.0.1" + parts[1])?.queryItems,
              items.first(where: { $0.name == "state" })?.value == state else { return nil }
        return items.first { $0.name == "code" }?.value ?? (items.contains { $0.name == "error" } ? "" : nil)
    }
}
