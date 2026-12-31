import CryptoKit
import Foundation

/// The owner's own Google Cloud client and the permission the owner gave it. Used for YouTube uploads and for reading Google Analytics.
public struct GoogleKeys: Codable, Sendable, Equatable {
    public let client: String, secret: String
    public var refresh: String
    /// The YouTube channel, for display.
    public var channel: String

    public static let scopes = ["https://www.googleapis.com/auth/youtube.upload", "https://www.googleapis.com/auth/youtube.readonly",
                                "https://www.googleapis.com/auth/analytics.readonly"]

    public init(client: String, secret: String, refresh: String = "", channel: String = "") throws {
        let client = client.trimmingCharacters(in: .whitespacesAndNewlines), secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard client.range(of: #"^[A-Za-z0-9-]+\.apps\.googleusercontent\.com\z"#, options: .regularExpression) != nil,
              (10..<200).contains(secret.count), secret.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw BotRuntime.Failure("Paste the client ID (…apps.googleusercontent.com) and the client secret of a desktop client.")
        }
        (self.client, self.secret, self.refresh, self.channel) = (client, secret, refresh, channel)
    }
}

public struct GoogleAccount: Sendable {
    public var keys: GoogleKeys
    var session: URLSession = .shared
    /// What signing in asks for.
    var scopes = GoogleKeys.scopes
    public init(keys: GoogleKeys, scopes: [String] = GoogleKeys.scopes) { self.keys = keys; self.scopes = scopes }

    public static func challenge(_ verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public func signInPage(redirect: String, state: String, verifier: String) -> URL {
        let fields = ["client_id": keys.client, "redirect_uri": redirect, "response_type": "code", "scope": scopes.joined(separator: " "), "state": state,
                      "code_challenge": Self.challenge(verifier), "code_challenge_method": "S256", "access_type": "offline", "prompt": "consent"]
        return URL(string: "https://accounts.google.com/o/oauth2/v2/auth?" + Self.form(fields))!
    }

    static func form(_ fields: [String: String]) -> String {
        fields.sorted { $0.key < $1.key }.map { "\($0.key)=\(XKeys.escape($0.value))" }.joined(separator: "&")
    }

    private func token(_ fields: [String: String]) throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form(fields.merging(["client_id": keys.client, "client_secret": keys.secret]) { a, _ in a }).utf8)
        let (data, response) = try ChatHTTPPoster.send(request, session: session)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw BotRuntime.Failure(json["error"] as? String == "invalid_grant" ? "Google ended the permission. Connect Google again."
                                     : "Google sign-in failed: \(json["error_description"] as? String ?? json["error"] as? String ?? "unknown error")")
        }
        return json
    }

    /// Exchanges the code of a finished sign-in and looks up the channel.
    public func finish(code: String, redirect: String, verifier: String) throws -> GoogleKeys {
        let json = try token(["grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "code_verifier": verifier])
        guard let refresh = json["refresh_token"] as? String, let access = json["access_token"] as? String else { throw BotRuntime.Failure("Google did not return a lasting permission. Try again.") }
        let granted = Set((json["scope"] as? String ?? "").split(separator: " ").map(String.init))
        if scopes == GoogleOffice.scopes {
            // Google lets people untick single permissions.
            guard granted.isSuperset(of: scopes) else { throw BotRuntime.Failure("Google did not get every permission. Sign in again and tick all three boxes.") }
            var next = keys
            next.refresh = refresh
            next.channel = try GoogleOfficeClient(account: self).address(access: access)
            return next
        }
        guard granted.contains(GoogleKeys.scopes[0]) || granted.contains(GoogleKeys.scopes[2]) else { throw BotRuntime.Failure("Neither YouTube nor Analytics was allowed.") }
        var next = keys
        next.refresh = refresh
        next.channel = ""
        if granted.contains(GoogleKeys.scopes[0]), granted.contains(GoogleKeys.scopes[1]) {
            let list = try get("https://www.googleapis.com/youtube/v3/channels?part=snippet&mine=true", access: access)
            next.channel = (((list["items"] as? [[String: Any]])?.first)?["snippet"] as? [String: Any])?["title"] as? String ?? ""
        }
        return next
    }

    func access() throws -> String {
        guard let value = try token(["grant_type": "refresh_token", "refresh_token": keys.refresh])["access_token"] as? String else { throw BotRuntime.Failure("Google returned no access.") }
        return value
    }

    func get(_ address: String, access: String, post body: [String: Any]? = nil) throws -> [String: Any] {
        var request = URLRequest(url: URL(string: address)!, timeoutInterval: 30)
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try ChatHTTPPoster.send(request, session: session)
        return try Self.answer(data, response)
    }

    static func answer(_ data: Data, _ response: URLResponse) throws -> [String: Any] {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            if status >= 500 { throw ChatPostError.uncertain }
            throw ChatPostError.failed("Google returned HTTP \(status): \(((json["error"] as? [String: Any])?["message"] as? String ?? "unknown error").prefix(300))")
        }
        return json
    }

    // MARK: Analytics

    /// "545377914", or an address of Google Analytics that contains "p545377914".
    public static func property(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.range(of: #"^\d{6,12}\z"#, options: .regularExpression) != nil { return text }
        guard text.contains("analytics.google.com"), let range = text.range(of: #"p\d{6,12}(?=/|$)"#, options: .regularExpression) else { return nil }
        return String(text[range].dropFirst())
    }

    /// Active users of the last seven full days, and where they came from.
    public func users(property: String) throws -> (count: Int, sources: String) {
        let access = try access(), address = "https://analyticsdata.googleapis.com/v1beta/properties/\(property):runReport"
        let range = [["startDate": "7daysAgo", "endDate": "yesterday"]], users = [["name": "activeUsers"]]
        let total = Self.rows(try get(address, access: access, post: ["dateRanges": range, "metrics": users]))
        let sources = Self.rows(try get(address, access: access, post: ["dateRanges": range, "metrics": users, "dimensions": [["name": "sessionSource"]], "limit": 8,
                                                                       "orderBys": [["metric": ["metricName": "activeUsers"], "desc": true] as [String: Any]]]))
        return (total.first?.value ?? 0, sources.map { "\($0.name) \($0.value)" }.joined(separator: ", "))
    }

    static func rows(_ json: [String: Any]) -> [(name: String, value: Int)] {
        (json["rows"] as? [[String: Any]] ?? []).map { row in
            (((row["dimensionValues"] as? [[String: Any]])?.first)?["value"] as? String ?? "",
             Int(((row["metricValues"] as? [[String: Any]])?.first)?["value"] as? String ?? "") ?? 0)
        }
    }

    // MARK: YouTube

    static func metadata(_ draft: PositionProposal) -> [String: Any] {
        ["snippet": ["title": draft.title, "description": draft.body, "categoryId": "28"],
         "status": ["privacyStatus": "public", "selfDeclaredMadeForKids": false, "containsSyntheticMedia": draft.synthetic]]
    }

    func upload(_ draft: PositionProposal, file: URL) throws -> Posted {
        let access = try access(), data = try Data(contentsOf: file, options: .mappedIfSafe)
        var start = URLRequest(url: URL(string: "https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status")!, timeoutInterval: 30)
        start.httpMethod = "POST"
        start.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        start.setValue("video/mp4", forHTTPHeaderField: "X-Upload-Content-Type")
        start.setValue(String(data.count), forHTTPHeaderField: "X-Upload-Content-Length")
        start.httpBody = try JSONSerialization.data(withJSONObject: Self.metadata(draft))
        let (reply, response) = try ChatHTTPPoster.send(start, session: session)
        _ = try Self.answer(reply, response)
        guard let place = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location").flatMap(URL.init(string:)), place.scheme == "https",
              place.host == "googleapis.com" || place.host?.hasSuffix(".googleapis.com") == true else { throw ChatPostError.failed("YouTube did not accept the upload.") }
        var put = URLRequest(url: place, timeoutInterval: 900)
        put.httpMethod = "PUT"
        put.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        put.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        put.httpBody = data
        let (done, final) = try ChatHTTPPoster.send(put, session: session)
        let json = try Self.answer(done, final)
        guard let id = json["id"] as? String else { throw ChatPostError.uncertain }
        let privacy = (json["status"] as? [String: Any])?["privacyStatus"] as? String ?? "public"
        return Posted(url: "https://www.youtube.com/watch?v=" + id, note: privacy == "public" ? "" : "YouTube set this video to \(privacy). Check it in YouTube Studio.")
    }

    public func stats(_ ids: [String]) throws -> [String: String] {
        let json = try get("https://www.googleapis.com/youtube/v3/videos?part=statistics&id=" + ids.prefix(50).map(XKeys.escape).joined(separator: ","), access: access())
        return Self.stats(json)
    }

    static func stats(_ json: [String: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for item in json["items"] as? [[String: Any]] ?? [] {
            guard let id = item["id"] as? String, let s = item["statistics"] as? [String: Any] else { continue }
            out[id] = "\(s["viewCount"] as? String ?? "0") views, \(s["likeCount"] as? String ?? "0") likes, \(s["commentCount"] as? String ?? "0") comments"
        }
        return out
    }
}

public struct Posted: Sendable {
    public let url: String
    /// Something the owner should know although it was published.
    public var note = ""
}

/// Sends an approved draft to the service it names.
public struct ServicePoster: PositionPoster {
    public init() {}
    public static func connected() -> [String] {
        if fixture != nil { return Positions.automatic }
        let store = ChatCredentials()
        return [store.x() == nil ? nil : Positions.x, store.google()?.channel.isEmpty == false ? Positions.youtube : nil].compactMap { $0 }
            + store.social().keys.map(\.rawValue).sorted()
    }
    private static var fixture: URL? {
        ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    }

    public func post(_ draft: PositionProposal, file: URL?, reply: PositionComment?) throws -> Posted {
        if let home = Self.fixture {
            // A test home never touches the network.
            let out = home.appendingPathComponent("outbox.txt"), old = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
            try (old + "[\(draft.channel)] \(draft.title)\(reply.map { " -> \($0.author)" } ?? "")\n\(draft.body)\n\(file?.lastPathComponent ?? "")\n---\n").write(to: out, atomically: true, encoding: .utf8)
            return Posted(url: draft.channel == Positions.x ? "https://x.com/i/status/test" : draft.channel == Positions.youtube ? "https://www.youtube.com/watch?v=test" : "https://example.com/test")
        }
        switch draft.channel {
        case Positions.x:
            guard let keys = ChatCredentials().x() else { throw ChatPostError.failed("X is not connected.") }
            return Posted(url: try XPoster(keys: keys).post(draft.body))
        case Positions.youtube:
            guard let keys = ChatCredentials().google(), let file else { throw ChatPostError.failed("YouTube is not connected.") }
            return try GoogleAccount(keys: keys).upload(draft, file: file)
        default:
            guard let service = SocialService(rawValue: draft.channel), let keys = ChatCredentials().social()[service] else { throw ChatPostError.failed("\(draft.channel) is not connected.") }
            let id = "orkyn-\(draft.position)-\(draft.id)", client = SocialClient(keys: keys)
            if let reply { return try client.reply(draft.body, to: reply, id: id) }
            return try client.post(draft.body, file: file, alt: draft.alt, id: id)
        }
    }
}
