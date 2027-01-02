import Foundation
import ToolulaCore

/// Optional ntfy-compatible HTTPS endpoint. The URL lives only as long as this share.
struct WorkflowPush {
    let endpoint: URL
    private var last: String?

    init?(_ raw: String) {
        guard let parts = URLComponents(string: raw), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, let url = parts.url,
              parts.path.range(of: #"^/[a-zA-Z0-9_-]{1,64}$"#, options: .regularExpression) != nil else { return nil }
        endpoint = url
    }

    mutating func next(_ flow: TeamWorkflow) -> URLRequest? {
        guard flow.state.needsOwner || flow.state.terminal else { return nil }
        let key = flow.current.id.uuidString + "\(flow.current.attempt)" + flow.state.rawValue
        guard key != last else { return nil }
        last = key
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("Orkyn", forHTTPHeaderField: "Title")
        request.setValue("no", forHTTPHeaderField: "Cache")
        request.httpBody = Data((flow.state.needsOwner ? String(localized: "有工作流等待审批。")
                                : String(localized: "工作流已结束，请查看结果。")).utf8)
        return request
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
