import XCTest
import WebKit
@testable import ToolulaAI

@MainActor
final class EgoBrowserTests: XCTestCase {
    private func call(_ args: [String: Any] = [:], click: Bool = false) -> ToolCall {
        ToolCall(id: "1", name: click ? "ego_click" : "ego_open",
                 arguments: String(decoding: try! JSONSerialization.data(withJSONObject: args), as: UTF8.self))
    }

    private let session = UUID()
    private let allow: @MainActor (ToolCall, String) async -> Bool = { _, _ in true }

    func testToolsAreOptInAndNotForAutomations() async {
        func names(_ mode: AgentBrowser, automation: Bool = false) -> Set<String> {
            Set(Tools.definitions(photo: false, automation: automation, computer: true, browser: mode)
                .compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
        }
        XCTAssertFalse(names(.builtIn).contains("ego_open"))
        XCTAssertTrue(names(.builtIn).contains("browser_open"))
        XCTAssertTrue(names(.chrome).contains("chrome_click"))
        XCTAssertFalse(names(.chrome).contains("browser_open"))
        XCTAssertTrue(names(.ego).isSuperset(of: ["ego_open", "ego_click"]))
        XCTAssertFalse(names(.ego, automation: true).contains("ego_open"))
        let context = ToolContext(workDir: FileManager.default.temporaryDirectory, approve: allow)
        let result = await Tools.run(call(["url": "example.org"]), ctx: context)
        XCTAssertTrue(result.contains("disabled"))
    }

    func testRejectsUnsafeInputAndDenialBeforeStarting() async {
        let browser = EgoBrowser(enabled: { true }) { _ in XCTFail("Should not run"); return "" }
        for url in ["file:///etc/hosts", "javascript:alert(1)", "https://a:b@example.org", "data:text/html,test", ""] {
            _ = await browser.perform(call(["url": url]), session: session) { _, _ in XCTFail("Should not ask"); return true }
        }
        _ = await browser.perform(call(["url": "example.org"]), session: session) { _, _ in false }
        _ = await browser.perform(call(["action": "resume"]), session: session, approve: allow)
        _ = await browser.perform(call(["element_id": 1], click: true), session: session, approve: allow)
        XCTAssertFalse(EgoCLI.trusted(URL(fileURLWithPath: "/bin/sh")))
    }

    func testHandoffRequiresConfirmationAndCannotBeReplayedAcrossSessions() async throws {
        var requests: [[String: Any]] = []
        let browser = EgoBrowser(enabled: { true }) { source in
            let data = Data(source.split(separator: "\n")[0].dropFirst("const req = ".count).dropLast().utf8)
            requests.append(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]))
            return #"ORKYN_EGO:{"state":"handoff","id":9}"#
        }
        let open = call(["url": "https://example.org"])
        _ = await browser.perform(open, session: session) { tool, _ in tool.name != "ego_resume" }
        _ = await browser.perform(call(), session: session) { _, _ in false }
        _ = await browser.perform(call(), session: UUID(), approve: allow)
        XCTAssertEqual(requests.count, 1)
        _ = await browser.perform(open, session: session, approve: allow)
        XCTAssertEqual(requests[1]["action"] as? String, "resume")
        XCTAssertEqual(requests[1]["id"] as? Int, 9)
        XCTAssertEqual(requests[1]["name"] as? String, requests[0]["name"] as? String)
        browser.reset()
        let count = requests.count
        _ = await browser.perform(call(), session: session, approve: allow)
        XCTAssertEqual(requests.count, count)
        _ = await browser.perform(open, session: UUID()) { tool, _ in tool.name != "ego_resume" }
        XCTAssertNotEqual(requests.last?["name"] as? String, requests[0]["name"] as? String)
    }

    /// Run the actual scripts and DOM actions on an offline page with only the vendor bindings substituted.
    func testDOMHandoffResumeTypeClickAndFinish() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let harness = #"""
        const console = {log: line => window.result = line};
        const location = {href: "https://example.org/"};
        const page = {
          goto: url => {
            window.place = url;
            document.body.innerHTML = '<input type="password" value="secret">';
          },
          url: () => window.place,
          evaluate: fn => typeof fn === "string" ? eval(fn) : fn()
        };
        const task = {
          get name() { return window.space }, spaceId: 7, page: () => page,
          handOff: () => window.owner = "agentDelegatedToUser",
          finish: () => window.owner = "user"
        };
        const createTaskSpace = name => { window.space = name; window.owner = "agent"; return task };
        const listTaskSpaces = () => [{name:window.space, id:7, ownership:window.owner}];
        const useTaskSpace = id => id === 7 && window.owner === "agent" ? task : null;
        const takeOverTaskSpace = id => {
          if (id !== 7 || window.owner !== "agentDelegatedToUser") throw Error("wrong takeover");
          window.owner = "agent";
          document.body.innerHTML = '<p>Welcome</p><input><button>Save</button>';
          document.querySelector("button").onclick = () => document.querySelector("p").innerText = "Saved";
          return task;
        };
        """#
        let browser = EgoBrowser(enabled: { true }) { source in
            do {
                let value = try await web.callAsyncJavaScript(harness + "\n" + source + "\nreturn window.result;",
                                                              arguments: [:], in: nil, contentWorld: .page)
                return try XCTUnwrap(value as? String) + "\n[7 ready]"
            } catch { XCTFail(String(describing: error)); throw error }
        }
        var approvals = [String]()
        let result = await browser.perform(call(["url":"https://example.org/"]), session: session) { tool, _ in
            approvals.append(tool.name)
            return true
        }
        XCTAssertEqual(approvals, ["ego_open", "ego_resume"])
        XCTAssertTrue(result.contains("Welcome"), result)
        XCTAssertFalse(result.contains("secret"))
        let text = #"x'); throw Error("injected"); // ` ${1+2}"#
        let fill = call(["element_id":1, "text":text], click:true)
        _ = await browser.perform(fill, session: session) { _, _ in false }
        let blank = try await web.evaluateJavaScript("document.querySelector('input').value")
        XCTAssertEqual(blank as? String, "")
        let filled = await browser.perform(fill, session: session, approve: allow)
        XCTAssertTrue(filled.contains(text), filled)
        let clicked = await browser.perform(call(["element_id":2], click:true), session: session, approve: allow)
        XCTAssertTrue(clicked.contains("Saved"), clicked)
        _ = await browser.perform(call(["action":"finish"]), session: session, approve: allow)
        let owner = try await web.evaluateJavaScript("window.owner")
        XCTAssertEqual(owner as? String, "user")
    }

    func testCLIStdinAndTimeout() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("#!/bin/sh\n[ \"$1\" = nodejs ] || exit 1\ncat\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        let result = try await EgoCLI.execute(file, "test input")
        XCTAssertEqual(result, "test input")
        try Data("#!/bin/sh\nexec /bin/sleep 10\n".utf8).write(to: file)
        let start = Date()
        do { _ = try await EgoCLI.execute(file, "test", timeout: 0.1); XCTFail("Expected timeout") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}
