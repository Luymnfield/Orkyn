import AVFoundation
import CryptoKit
import Foundation
import ImageIO

/// What a draft carries besides its text, by the ending of the file.
enum PostMedia {
    case video, picture
    static func of(_ file: String) -> PostMedia? { file.isEmpty ? nil : file.hasSuffix(".mp4") ? .video : .picture }
}

/// Services with an official way to post from a program. The owner connects an account of their own with access data made in the service's settings.
public enum SocialService: String, CaseIterable, Codable, Sendable, Identifiable {
    case bluesky = "Bluesky", mastodon = "Mastodon", telegram = "Telegram", discord = "Discord", linkedin = "LinkedIn", instagram = "Instagram"

    public var id: String { rawValue }

    /// Names of the values the owner pastes, as the service calls them.
    public var fields: [(name: String, secret: Bool)] {
        switch self {
        case .bluesky: return [("Handle", false), ("App Password", true)]
        case .mastodon: return [("Server", false), ("Access Token", true)]
        case .telegram: return [("Bot Token", true), ("Channel", false)]
        case .discord: return [("Webhook URL", true)]
        case .linkedin: return [("Access Token", true)]
        case .instagram: return [("Instagram Account ID", false), ("Access Token", true)]
        }
    }

    public var setupPage: URL {
        switch self {
        case .bluesky: return URL(string: "https://bsky.app/settings/app-passwords")!
        case .mastodon: return URL(string: "https://joinmastodon.org/servers")!
        case .telegram: return URL(string: "https://t.me/BotFather")!
        case .discord: return URL(string: "https://support.discord.com/hc/en-us/articles/228383668-Intro-to-Webhooks")!
        case .linkedin: return URL(string: "https://www.linkedin.com/developers/apps")!
        case .instagram: return URL(string: "https://developers.facebook.com/apps")!
        }
    }

    var needsVideo: Bool { self == .instagram }
    /// Whether comments can be read and answered with the same permission.
    var hasComments: Bool { [.bluesky, .mastodon, .instagram].contains(self) }
    /// Whether results of a post can be read with the same permission.
    var hasStats: Bool { [.bluesky, .mastodon, .instagram].contains(self) }

    /// Nil if the text fits.
    func problem(_ text: String, _ media: PostMedia?) -> String? {
        let count: Int, limit: Int
        switch self {
        case .bluesky:
            (count, limit) = (text.count, 300)
            if text.utf8.count > 3000 { return "The post is too long for Bluesky." }
        case .mastodon:
            // Every link counts as 23 characters.
            count = Positions.links(text).reduce(text.count) { $0 - $1.text.count + 23 }
            limit = 500
        case .telegram: (count, limit) = (text.utf16.count, media == nil ? 4096 : 1024)
        case .discord: (count, limit) = (text.utf16.count, 2000)
        case .linkedin: (count, limit) = (text.utf16.count, 3000)
        case .instagram: (count, limit) = (text.utf16.count, 2200)
        }
        if count > limit { return "The post is too long for \(rawValue): \(count) of \(limit)." }
        if needsVideo, media != .video { return "\(rawValue) needs a video made with job_video." }
        return nil
    }

    var brief: String {
        switch self {
        case .bluesky: return "at most 300 characters, optional picture or video. People there value a personal, factual tone."
        case .mastodon: return "at most 500 characters, a link counts 23, optional picture or video. Say openly that it is the product's own account."
        case .telegram: return "at most 4096 characters, 1024 with a picture or video. For people who subscribed: news and useful tips."
        case .discord: return "at most 2000 characters, optional picture or video. For the product's own server."
        case .linkedin: return "at most 3000 characters, optional picture or video. Start with the reader's problem at work."
        case .instagram: return "video is required (upright, made with job_video), body is the caption with at most 2200 characters. Links in captions cannot be opened, so name the site instead."
        }
    }
}

public struct SocialKeys: Codable, Sendable, Equatable {
    public let service: SocialService
    let values: [String]
    /// The account the service reported, for display.
    public var account = ""

    public init(_ service: SocialService, _ raw: [String]) throws {
        self.service = service
        var v = raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func failure(_ text: String) -> BotRuntime.Failure { BotRuntime.Failure(text) }
        func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        guard v.count == service.fields.count, v.allSatisfy({ !$0.isEmpty && $0.count < 1000 && $0.utf8.allSatisfy { (33...126).contains($0) } }) else {
            throw failure("Fill in every field. The values contain no spaces.")
        }
        switch service {
        case .bluesky:
            if v[0].hasPrefix("@") { v[0].removeFirst() }
            guard matches(v[0], #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+\z"#) else { throw failure("Enter the full handle, such as name.bsky.social.") }
            // The main password would give far more access than posting needs.
            guard matches(v[1], #"^[a-z0-9]{4}(-[a-z0-9]{4}){3}\z"#) else { throw failure("Use an app password (xxxx-xxxx-xxxx-xxxx), not the password of the account.") }
        case .mastodon:
            for prefix in ["https://", "http://"] where v[0].lowercased().hasPrefix(prefix) { v[0].removeFirst(prefix.count) }
            v[0] = v[0].lowercased().split(separator: "/").first.map(String.init) ?? ""
            guard matches(v[0], #"^[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}\z"#) else { throw failure("Enter the server, such as mastodon.social.") }
        case .telegram:
            guard matches(v[0], #"^\d{5,}:[A-Za-z0-9_-]{30,}\z"#) else { throw failure("Paste the token that BotFather gave you.") }
            if let range = v[1].range(of: "t.me/") { v[1] = "@" + v[1][range.upperBound...] }
            guard matches(v[1], #"^(@[A-Za-z][A-Za-z0-9_]{3,}|-100\d{5,})\z"#) else { throw failure("Enter the channel as @name.") }
        case .discord:
            guard matches(v[0], #"^https://(ptb\.|canary\.)?discord\.com/api/(v\d+/)?webhooks/\d+/[A-Za-z0-9_-]+\z"#) else { throw failure("Paste the webhook address (https://discord.com/api/webhooks/…).") }
        case .linkedin: break
        case .instagram:
            guard matches(v[0], #"^\d{5,}\z"#) else { throw failure("The Instagram account ID contains only digits.") }
        }
        values = v
    }
}

/// Talks to the official interfaces. Blocks, so never call it on the main thread.
struct SocialClient: Sendable {
    let keys: SocialKeys
    var session: URLSession = .shared
    /// Seconds between two looks at a video that is still being processed.
    var pause: TimeInterval = 3
    static let graph = "v27.0"

    private var name: String { keys.service.rawValue }
    var v: [String] { keys.values }

    // MARK: Requests

    @discardableResult
    func send(_ method: String, _ address: String, token: String? = nil, json: [String: Any]? = nil, data: Data? = nil, type: String? = nil,
                      headers: [String: String] = [:], accept: Int? = nil, timeout: TimeInterval = 30) throws -> (json: Any?, response: HTTPURLResponse?) {
        guard let url = URL(string: address), url.scheme == "https" else { throw ChatPostError.failed("\(name): invalid address.") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let data {
            request.httpBody = data
            request.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (body, response) = try ChatHTTPPoster.send(request, session: session)
        let http = response as? HTTPURLResponse, status = http?.statusCode ?? 0
        let answer = try? JSONSerialization.jsonObject(with: body)
        guard (200..<300).contains(status) || status == accept else {
            if status >= 500 { throw ChatPostError.uncertain }
            let reason = Self.reason(answer).map { ": \($0.prefix(300))" } ?? "."
            throw ChatPostError.failed(status == 401 ? "\(name) no longer accepts the access data. Connect it again\(reason)" : "\(name) returned HTTP \(status)\(reason)")
        }
        return (answer, http)
    }

    func object(_ answer: (json: Any?, response: HTTPURLResponse?)) -> [String: Any] { answer.json as? [String: Any] ?? [:] }

    static func reason(_ json: Any?) -> String? {
        guard let json = json as? [String: Any] else { return nil }
        if let error = json["error"] as? [String: Any] { return error["error_user_msg"] as? String ?? error["message"] as? String }
        return json["description"] as? String ?? json["message"] as? String ?? json["error_description"] as? String ?? json["error"] as? String
    }

    /// Nothing is public before the last request, so a lost answer up to there is a plain failure and may be repeated.
    func prepare<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch ChatPostError.uncertain { throw ChatPostError.failed("\(name) did not answer in time. Nothing was published.") }
    }

    /// Asks until `done` has a value, for at most ten minutes.
    private func wait<T>(_ done: () throws -> T?) throws -> T {
        for _ in 0..<200 {
            if let value = try done() { return value }
            Thread.sleep(forTimeInterval: pause)
        }
        throw ChatPostError.failed("\(name) did not finish processing the video. Nothing was published.")
    }

    static func multipart(_ fields: [(String, String)], file: (field: String, media: Upload)?, boundary: String) -> Data {
        var out = Data()
        for (key, value) in fields { out.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8)) }
        if let file {
            out.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(file.field)\"; filename=\"\(file.media.name)\"\r\nContent-Type: \(file.media.type)\r\n\r\n".utf8))
            out.append(file.media.data)
            out.append(Data("\r\n".utf8))
        }
        out.append(Data("--\(boundary)--\r\n".utf8))
        return out
    }

    private func form(_ address: String, token: String? = nil, _ fields: [(String, String)], file: Upload, field: String) throws -> (json: Any?, response: HTTPURLResponse?) {
        let boundary = "orkyn-" + UUID().uuidString
        let data = Self.multipart(fields, file: (field, file), boundary: boundary)
        return try send("POST", address, token: token, data: data, type: "multipart/form-data; boundary=" + boundary, timeout: 600)
    }

    // MARK: Account

    /// Checks the access data without posting and returns the account's name.
    func account() throws -> String {
        let found: String?
        switch keys.service {
        case .bluesky: found = try login().handle
        case .mastodon:
            found = (object(try send("GET", "https://\(v[0])/api/v1/accounts/verify_credentials", token: v[1]))["username"] as? String).map { "\($0)@\(v[0])" }
        case .telegram:
            let bot = try telegram("getMe", [:])["id"] as? Int64 ?? 0
            let chat = try telegram("getChat", ["chat_id": v[1]])
            guard chat["type"] as? String == "channel" else { throw ChatPostError.failed("This is not a Telegram channel.") }
            let member = try telegram("getChatMember", ["chat_id": v[1], "user_id": bot])
            guard member["can_post_messages"] as? Bool == true else { throw ChatPostError.failed("Make the bot an administrator of the channel and allow it to post messages.") }
            found = chat["title"] as? String
        case .discord: found = object(try send("GET", v[0]))["name"] as? String
        case .linkedin: found = try member().name
        case .instagram: found = object(try send("GET", "https://graph.facebook.com/\(Self.graph)/\(v[0])?fields=username", token: v[1]))["username"] as? String
        }
        guard let found, !found.isEmpty else { throw ChatPostError.failed("\(name) did not return an account.") }
        return found
    }

    // MARK: Posting

    /// A file as it goes out.
    struct Upload {
        let name: String, type: String, data: Data
        var size: (Int, Int)?, alt = ""
        var isPicture: Bool { type != "video/mp4" }
    }

    static func upload(_ file: URL, alt: String) throws -> Upload {
        if PostMedia.of(file.lastPathComponent) == .video {
            return Upload(name: file.lastPathComponent, type: "video/mp4", data: try Data(contentsOf: file, options: .mappedIfSafe), size: size(file))
        }
        // Drawn again as JPEG under 950 KB: Bluesky takes no more, and nothing hidden in the file goes out.
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { throw ChatPostError.failed("The picture cannot be read.") }
        for side in [2000, 1600, 1200, 800] {
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary),
                  let c = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { break }
            let all = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(all); c.draw(image, in: all)
            guard let flat = c.makeImage() else { break }
            for quality in [0.92, 0.8, 0.65] {
                let data = NSMutableData()
                guard let out = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { break }
                CGImageDestinationAddImage(out, flat, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                if CGImageDestinationFinalize(out), data.length < 950_000 { return Upload(name: "picture.jpg", type: "image/jpeg", data: data as Data, size: (image.width, image.height), alt: alt) }
            }
        }
        throw ChatPostError.failed("The picture cannot be read.")
    }

    /// `id` stays the same when the same draft is sent again.
    func post(_ text: String, file: URL?, alt: String = "", id: String) throws -> Posted {
        let file = try file.map { try Self.upload($0, alt: alt) }
        switch keys.service {
        case .bluesky: return try bluesky(text, file)
        case .mastodon: return try mastodon(text, file, id)
        case .telegram:
            let sent = file == nil ? try telegram("sendMessage", ["chat_id": v[1], "text": text])
                : try telegramResult(form("https://api.telegram.org/bot\(v[0])/\(file!.isPicture ? "sendPhoto" : "sendVideo")", [("chat_id", v[1]), ("caption", text)] + (file!.isPicture ? [] : [("supports_streaming", "true")]),
                                          file: file!, field: file!.isPicture ? "photo" : "video"))
            guard let message = sent["message_id"] as? Int else { throw ChatPostError.uncertain }
            return Posted(url: ((sent["chat"] as? [String: Any])?["username"] as? String).map { "https://t.me/\($0)/\(message)" } ?? "")
        case .discord:
            let hook = prepareHook()
            var body: [String: Any] = ["content": text, "allowed_mentions": ["parse": [String]()]]
            let answer: [String: Any]
            if let file {
                if file.isPicture { body["attachments"] = [["id": 0, "description": file.alt]] }
                guard file.data.count <= 20 << 20 else { throw ChatPostError.failed("Discord accepts files up to 20 MB.") }
                answer = object(try form(v[0] + "?wait=true", [("payload_json", String(decoding: JSONSerialization.data(withJSONObject: body), as: UTF8.self))], file: file, field: "files[0]"))
            } else { answer = object(try send("POST", v[0] + "?wait=true", json: body)) }
            guard let message = answer["id"] as? String else { throw ChatPostError.uncertain }
            let channel = answer["channel_id"] as? String ?? ""
            return Posted(url: hook.map { "https://discord.com/channels/\($0)/\(channel)/\(message)" } ?? "")
        case .linkedin: return try linkedin(text, file)
        case .instagram:
            guard let file, !file.isPicture else { throw ChatPostError.failed("Instagram needs a video.") }
            return try instagram(text, file.data)
        }
    }

    /// The server of the webhook, only for the link to the message.
    private func prepareHook() -> String? { (try? send("GET", v[0])).flatMap { object($0)["guild_id"] as? String } }

    private func telegram(_ method: String, _ body: [String: Any]) throws -> [String: Any] {
        try telegramResult(send("POST", "https://api.telegram.org/bot\(v[0])/\(method)", json: body))
    }
    private func telegramResult(_ answer: (json: Any?, response: HTTPURLResponse?)) throws -> [String: Any] {
        guard let result = object(answer)["result"] as? [String: Any] else { throw ChatPostError.uncertain }
        return result
    }

    // MARK: Bluesky

    typealias Login = (handle: String, did: String, token: String, host: String)
    func login() throws -> Login {
        let s = object(try send("POST", "https://bsky.social/xrpc/com.atproto.server.createSession", json: ["identifier": v[0], "password": v[1]]))
        guard let did = s["did"] as? String, let token = s["accessJwt"] as? String else { throw ChatPostError.failed("Bluesky did not accept the sign-in.") }
        let services = (s["didDoc"] as? [String: Any])?["service"] as? [[String: Any]] ?? []
        let home = services.first { ($0["id"] as? String)?.hasSuffix("#atproto_pds") == true }?["serviceEndpoint"] as? String
        // The token only goes to servers of Bluesky itself.
        let host = home.flatMap { URL(string: $0)?.host }.flatMap { $0.hasSuffix(".bsky.network") ? $0 : nil } ?? "bsky.social"
        return (s["handle"] as? String ?? v[0], did, token, host)
    }

    /// Links and hashtags are marked by byte positions. Without that they stay plain text.
    static func facets(_ text: String) -> [[String: Any]] {
        func mark(_ range: Range<String.Index>, _ feature: [String: Any]) -> [String: Any] {
            let start = text[..<range.lowerBound].utf8.count
            return ["index": ["byteStart": start, "byteEnd": start + text[range].utf8.count], "features": [feature]]
        }
        var out: [[String: Any]] = [], from = text.startIndex
        for link in Positions.links(text) {
            guard let range = text.range(of: link.text, range: from..<text.endIndex) else { continue }
            from = range.upperBound
            out.append(mark(range, ["$type": "app.bsky.richtext.facet#link", "uri": secure(link.url)]))
        }
        for match in text.matches(of: #/(?:^|\s)(#[\p{L}\p{N}_]*\p{L}[\p{L}\p{N}_]*)/#) {
            out.append(mark(match.output.1.startIndex..<match.output.1.endIndex, ["$type": "app.bsky.richtext.facet#tag", "tag": String(match.output.1.dropFirst())]))
        }
        return out
    }

    /// "toolula.com" in a text is read as http.
    static func secure(_ url: URL) -> String {
        let text = url.absoluteString
        return text.hasPrefix("http://") ? "https://" + text.dropFirst(7) : text
    }

    func blueskyRecord(_ text: String) -> [String: Any] {
        ["$type": "app.bsky.feed.post", "text": text, "createdAt": Date().ISO8601Format(.init(includingFractionalSeconds: true)), "facets": Self.facets(text)]
    }

    private func bluesky(_ text: String, _ file: Upload?) throws -> Posted {
        let (me, record) = try prepare { () -> (Login, [String: Any]) in
            let me = try login()
            var record = blueskyRecord(text)
            if let file {
                var media: [String: Any] = file.size.map { ["aspectRatio": ["width": $0.0, "height": $0.1]] } ?? [:]
                if file.isPicture {
                    guard let blob = object(try send("POST", "https://\(me.host)/xrpc/com.atproto.repo.uploadBlob", token: me.token, data: file.data, type: file.type, timeout: 120))["blob"] else { throw ChatPostError.failed("Bluesky did not accept the picture.") }
                    media["image"] = blob
                    media["alt"] = file.alt
                    record["embed"] = ["$type": "app.bsky.embed.images", "images": [media]] as [String: Any]
                } else {
                    media["$type"] = "app.bsky.embed.video"
                    media["video"] = try blueskyVideo(file.data, me)
                    record["embed"] = media
                }
            }
            return (me, record)
        }
        return try blueskyCreate(record, me)
    }

    func blueskyCreate(_ record: [String: Any], _ me: Login) throws -> Posted {
        let sent = object(try send("POST", "https://\(me.host)/xrpc/com.atproto.repo.createRecord", token: me.token, json: ["repo": me.did, "collection": "app.bsky.feed.post", "record": record]))
        guard let key = (sent["uri"] as? String)?.split(separator: "/").last else { throw ChatPostError.uncertain }
        return Posted(url: "https://bsky.app/profile/\(me.did)/post/\(key)")
    }

    private func blueskyVideo(_ data: Data, _ me: Login) throws -> Any {
        let until = Int(Date().timeIntervalSince1970) + 1800
        let auth = object(try send("GET", "https://\(me.host)/xrpc/com.atproto.server.getServiceAuth?aud=\(XKeys.escape("did:web:" + me.host))&lxm=com.atproto.repo.uploadBlob&exp=\(until)", token: me.token))
        guard let token = auth["token"] as? String else { throw ChatPostError.failed("Bluesky did not allow the video.") }
        let first = object(try send("POST", "https://video.bsky.app/xrpc/app.bsky.video.uploadVideo?did=\(XKeys.escape(me.did))&name=\(XKeys.escape(UUID().uuidString + ".mp4"))",
                                    token: token, data: data, type: "video/mp4", accept: 409, timeout: 600))
        // 409: the service already has this file and names its earlier job.
        var job = first["jobStatus"] as? [String: Any] ?? first
        guard let id = job["jobId"] as? String else { throw ChatPostError.failed("Bluesky did not accept the video.") }
        return try wait {
            if let blob = job["blob"] { return blob }
            if job["state"] as? String == "JOB_STATE_FAILED" { throw ChatPostError.failed("Bluesky could not process the video: \(job["message"] as? String ?? job["error"] as? String ?? "unknown error")") }
            job = object(try send("GET", "https://video.bsky.app/xrpc/app.bsky.video.getJobStatus?jobId=\(XKeys.escape(id))"))["jobStatus"] as? [String: Any] ?? [:]
            return job["blob"]
        }
    }

    static func size(_ file: URL) -> (Int, Int)? {
        final class Box: @unchecked Sendable { var size: CGSize? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Task.detached {
            box.size = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video).first?.load(.naturalSize)
            done.signal()
        }
        guard done.wait(timeout: .now() + 20) == .success, let size = box.size, size.width > 0, size.height > 0 else { return nil }
        return (Int(size.width), Int(size.height))
    }

    // MARK: Mastodon

    private func mastodon(_ text: String, _ file: Upload?, _ id: String) throws -> Posted {
        var body: [String: Any] = ["status": text, "visibility": "public"]
        if let file {
            body["media_ids"] = [try prepare { () -> String in
                guard let media = object(try form("https://\(v[0])/api/v2/media", token: v[1], file.alt.isEmpty ? [] : [("description", file.alt)], file: file, field: "file"))["id"] as? String else { throw ChatPostError.failed("Mastodon did not accept the file.") }
                // 206 while it is processed, 200 when it can be attached.
                return try wait { try send("GET", "https://\(v[0])/api/v1/media/\(XKeys.escape(media))", token: v[1]).response?.statusCode == 200 ? media : nil }
            }]
        }
        return try mastodonCreate(body, id)
    }

    func mastodonCreate(_ body: [String: Any], _ id: String) throws -> Posted {
        let sent = object(try send("POST", "https://\(v[0])/api/v1/statuses", token: v[1], json: body, headers: ["Idempotency-Key": id]))
        guard let key = sent["id"] as? String else { throw ChatPostError.uncertain }
        // Built here, because the address in the answer comes from the server.
        let user = (sent["account"] as? [String: Any])?["username"] as? String ?? ""
        return Posted(url: "https://\(v[0])/@\(XKeys.escape(user))/\(XKeys.escape(key))")
    }

    // MARK: LinkedIn

    private static let restli = ["X-Restli-Protocol-Version": "2.0.0"]

    private func member() throws -> (id: String, name: String) {
        let me = object(try send("GET", "https://api.linkedin.com/v2/userinfo", token: v[0]))
        guard let id = me["sub"] as? String else { throw ChatPostError.failed("LinkedIn did not return the member.") }
        return (id, me["name"] as? String ?? id)
    }

    private func linkedin(_ text: String, _ file: Upload?) throws -> Posted {
        let body = try prepare { () -> [String: Any] in
            let author = "urn:li:person:" + (try member().id)
            var content: [String: Any] = ["shareCommentary": ["text": text], "shareMediaCategory": "NONE"]
            if let file {
                let register: [String: Any] = ["registerUploadRequest": ["recipes": ["urn:li:digitalmediaRecipe:feedshare-\(file.isPicture ? "image" : "video")"], "owner": author,
                                                                         "serviceRelationships": [["relationshipType": "OWNER", "identifier": "urn:li:userGeneratedContent"]]] as [String: Any]]
                let value = object(try send("POST", "https://api.linkedin.com/v2/assets?action=registerUpload", token: v[0], json: register, headers: Self.restli))["value"] as? [String: Any]
                let way = (value?["uploadMechanism"] as? [String: Any])?["com.linkedin.digitalmedia.uploading.MediaUploadHttpRequest"] as? [String: Any]
                guard let asset = value?["asset"] as? String, let place = way?["uploadUrl"] as? String, let host = URL(string: place)?.host,
                      host == "linkedin.com" || host.hasSuffix(".linkedin.com") else { throw ChatPostError.failed("LinkedIn did not accept the file.") }
                try send("PUT", place, token: v[0], data: file.data, type: "application/octet-stream", timeout: 600)
                content["shareMediaCategory"] = file.isPicture ? "IMAGE" : "VIDEO"
                content["media"] = [["status": "READY", "media": asset, "description": ["text": file.alt]] as [String: Any]]
            } else if let link = Positions.links(text).first {
                content["shareMediaCategory"] = "ARTICLE"
                content["media"] = [["status": "READY", "originalUrl": Self.secure(link.url)]]
            }
            return ["author": author, "lifecycleState": "PUBLISHED", "specificContent": ["com.linkedin.ugc.ShareContent": content],
                    "visibility": ["com.linkedin.ugc.MemberNetworkVisibility": "PUBLIC"]]
        }
        let sent = try send("POST", "https://api.linkedin.com/v2/ugcPosts", token: v[0], json: body, headers: Self.restli)
        guard let id = sent.response?.value(forHTTPHeaderField: "X-RestLi-Id") ?? object(sent)["id"] as? String else { throw ChatPostError.uncertain }
        return Posted(url: "https://www.linkedin.com/feed/update/" + id)
    }

    // MARK: Instagram

    private func instagram(_ text: String, _ data: Data) throws -> Posted {
        let base = "https://graph.facebook.com/\(Self.graph)/"
        let container = try prepare { () -> String in
            guard let id = object(try send("POST", base + v[0] + "/media", token: v[1], json: ["media_type": "REELS", "upload_type": "resumable", "caption": text]))["id"] as? String else {
                throw ChatPostError.failed("Instagram did not accept the video.")
            }
            try send("POST", "https://rupload.facebook.com/ig-api-upload/\(Self.graph)/\(XKeys.escape(id))", data: data, type: "application/octet-stream",
                     headers: ["Authorization": "OAuth " + v[1], "offset": "0", "file_size": String(data.count)], timeout: 600)
            return try wait {
                switch object(try send("GET", base + XKeys.escape(id) + "?fields=status_code", token: v[1]))["status_code"] as? String {
                case "FINISHED": return id
                case "ERROR", "EXPIRED": throw ChatPostError.failed("Instagram could not process the video.")
                default: return nil
                }
            }
        }
        guard let media = object(try send("POST", base + v[0] + "/media_publish", token: v[1], json: ["creation_id": container]))["id"] as? String else { throw ChatPostError.uncertain }
        let link = (try? send("GET", base + XKeys.escape(media) + "?fields=permalink", token: v[1])).flatMap { object($0)["permalink"] as? String } ?? ""
        return Posted(url: link.hasPrefix("https://www.instagram.com/") ? link : "")
    }

    // MARK: Results

    /// By the last part of the post's address.
    func stats(_ posts: [PositionProposal]) throws -> [String: String] {
        func n(_ item: [String: Any], _ key: String) -> Int { item[key] as? Int ?? 0 }
        var out: [String: String] = [:]
        switch keys.service {
        case .bluesky:
            let list = posts.prefix(25).compactMap { post -> String? in
                let parts = post.url.split(separator: "/")
                return parts.count == 6 && parts[1] == "bsky.app" ? "uris=" + XKeys.escape("at://\(parts[3])/app.bsky.feed.post/\(parts[5])") : nil
            }
            guard !list.isEmpty else { return out }
            for item in object(try send("GET", "https://public.api.bsky.app/xrpc/app.bsky.feed.getPosts?" + list.joined(separator: "&")))["posts"] as? [[String: Any]] ?? [] {
                guard let id = (item["uri"] as? String)?.split(separator: "/").last else { continue }
                out[String(id)] = "\(n(item, "likeCount")) likes, \(n(item, "repostCount") + n(item, "quoteCount")) reposts, \(n(item, "replyCount")) replies"
            }
        case .mastodon:
            for post in posts.prefix(20) where post.url.hasPrefix("https://\(v[0])/") {
                let id = Positions.serviceID(post)
                // A post the owner deleted must not hide the others.
                guard let item = try? object(send("GET", "https://\(v[0])/api/v1/statuses/\(XKeys.escape(id))", token: v[1])) else { continue }
                out[id] = "\(n(item, "favourites_count")) likes, \(n(item, "reblogs_count")) reposts, \(n(item, "replies_count")) replies"
            }
        case .instagram:
            for item in object(try send("GET", "https://graph.facebook.com/\(Self.graph)/\(v[0])/media?fields=permalink,like_count,comments_count&limit=50", token: v[1]))["data"] as? [[String: Any]] ?? [] {
                guard let id = (item["permalink"] as? String)?.split(separator: "/").last else { continue }
                out[String(id)] = "\(n(item, "like_count")) likes, \(n(item, "comments_count")) comments"
            }
        case .telegram, .discord, .linkedin: break
        }
        return out
    }
}

extension SocialKeys {
    /// Signs in once without posting and returns the keys with the account's name.
    public func checked() throws -> SocialKeys {
        var next = self
        next.account = try SocialClient(keys: self).account()
        return next
    }
    public func stats(_ posts: [PositionProposal]) throws -> [String: String] { try SocialClient(keys: self).stats(posts) }
}

/// Sites where the owner has to publish: no open interface, or rules that ask for a person.
public enum HandoffSite: String, CaseIterable, Sendable {
    case tiktok = "TikTok", reddit = "Reddit", xiaohongshu = "小红书", hackerNews = "Hacker News", productHunt = "Product Hunt", dev = "DEV"

    /// Hacker News takes no generated text, and DEV no AI-assisted text that promotes a product. The owner writes there.
    public var ownWords: Bool { self == .hackerNews || self == .dev }

    static func named(_ channel: String) -> HandoffSite? {
        let name = channel.lowercased()
        if name.hasPrefix("reddit") || name.hasPrefix("r/") { return .reddit }
        switch name {
        case "tiktok": return .tiktok
        case "小红书", "xiaohongshu", "rednote", "xhs": return .xiaohongshu
        case "hacker news", "hackernews", "hn", "show hn": return .hackerNews
        case "product hunt", "producthunt": return .productHunt
        case "dev", "dev.to", "dev community": return .dev
        default: return nil
        }
    }

    public static func of(_ draft: PositionProposal) -> HandoffSite? { named(draft.channel) }

    /// The page to publish on, filled in as far as the site allows.
    public func page(_ draft: PositionProposal) -> URL {
        var parts: URLComponents
        switch self {
        case .tiktok: parts = URLComponents(string: "https://www.tiktok.com/tiktokstudio/upload")!
        case .xiaohongshu: parts = URLComponents(string: "https://creator.xiaohongshu.com/publish/publish")!
        case .productHunt: parts = URLComponents(string: "https://www.producthunt.com/posts/new")!
        case .dev: parts = URLComponents(string: "https://dev.to/new")!
        case .hackerNews:
            parts = URLComponents(string: "https://news.ycombinator.com/submitlink")!
            if let link = Positions.links(draft.body).first { parts.queryItems = [URLQueryItem(name: "u", value: SocialClient.secure(link.url))] }
        case .reddit:
            let group = draft.channel.firstMatch(of: #/r\/([A-Za-z0-9_]{2,21})/#).map { "/r/\($0.output.1)" } ?? ""
            parts = URLComponents(string: "https://www.reddit.com\(group)/submit")!
            parts.queryItems = [URLQueryItem(name: "type", value: "TEXT"), URLQueryItem(name: "title", value: draft.title)]
        }
        return parts.url!
    }

    var brief: String {
        switch self {
        case .tiktok: return "video from job_video, body is the caption."
        case .reddit: return "channel \"Reddit r/name\". Read that community's rules on self-promotion first and quote the rule in reason. Say openly that it is the owner's own product."
        case .xiaohongshu: return "Chinese, title at most 20 characters, body at most 1000."
        case .hackerNews: return "generated text is forbidden there. body is a note for the owner only: the link to submit and verified facts. Never write a post or a comment for them."
        case .productHunt: return "title is the tagline with at most 60 characters, body has the description and the list of pictures."
        case .dev: return "AI-assisted articles must not promote a product there. body is a note for the owner only: an outline and verified facts for an article they write themselves."
        }
    }
}
