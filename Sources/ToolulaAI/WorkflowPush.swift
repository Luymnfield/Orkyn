import Foundation
import ToolulaCore

/// Optional ntfy-compatible HTTPS endpoint.
struct WorkflowPush {
    let endpoint: URL
    /// What was waiting in each workflow when it was last looked at.
    private var told: [UUID: Set<String>] = [:]

    /// What has to be typed into the ntfy app.
    var topic: String { endpoint.host == "ntfy.sh" ? endpoint.lastPathComponent : endpoint.absoluteString }

    init?(_ raw: String) {
        guard let parts = URLComponents(string: raw), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, let url = parts.url,
              parts.path.range(of: #"^/[a-zA-Z0-9_-]{1,64}$"#, options: .regularExpression) != nil else { return nil }
        endpoint = url
    }

    /// One notice for everything that came up since the last call. It never says what.
    mutating func next(_ flows: [TeamWorkflow]) -> URLRequest? {
        var waiting = false, ended = false
        for flow in flows {
            guard !flow.state.terminal else {
                // What ended before is no news.
                if told.removeValue(forKey: flow.id) != nil { ended = true }
                continue
            }
            let steps = Set(flow.steps.filter { [.waiting, .reviewing].contains($0.phase) }.map { $0.id.uuidString + $0.phase.rawValue + "\($0.attempt)" })
            if !steps.subtracting(told[flow.id] ?? []).isEmpty { waiting = true }
            told[flow.id] = steps
        }
        guard waiting || ended else { return nil }
        return request(waiting ? String(localized: "有工作流等你决定。") : String(localized: "工作流已结束，请查看结果。"))
    }

    func request(_ text: String) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("Orkyn", forHTTPHeaderField: "Title")
        request.setValue("no", forHTTPHeaderField: "Cache")
        request.httpBody = Data(text.utf8)
        return request
    }

    /// A topic that nobody can guess. It stays the same, so the phone subscribes only once.
    static func own(_ defaults: UserDefaults = .standard) -> WorkflowPush {
        if let saved = defaults.string(forKey: "workflowPushTopic").flatMap(WorkflowPush.init) { return saved }
        let topic = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let push = WorkflowPush("https://ntfy.sh/orkyn-" + topic)!
        defaults.set(push.endpoint.absoluteString, forKey: "workflowPushTopic")
        return push
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func send(_ request: URLRequest) async throws {
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (_, reply) = try await session.data(for: request)
        guard let http = reply as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
    }
}
