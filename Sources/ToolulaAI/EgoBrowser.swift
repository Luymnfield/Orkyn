import Foundation

enum AgentBrowser: String {
    case builtIn, chrome, ego

    static let key = "agentBrowser"
    static var selected: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .builtIn
    }

    @MainActor static var local: Self {
        let choice = selected
        return choice == .chrome && !ComputerControl.shared.enabled ? .builtIn : choice
    }

    var guidance: String {
        switch self {
        case .builtIn: "Use browser_open for browsing and chrome_open for signed-in sites when available."
        case .chrome: "Use chrome_open and chrome_click for websites."
        case .ego: "Use ego_open and ego_click for websites. For login or human verification call ego_open(action: handoff). Stop if denied. When done call ego_open(action: finish) unless the user needs the page."
        }
    }
}

/// A space is private to one interactive conversation. The browser profile may share logins.
@MainActor
final class EgoBrowser {
    static let shared = EgoBrowser()
    typealias Runner = (String) async throws -> String
    private let run: Runner
    private let enabled: () -> Bool

    init(enabled: @escaping () -> Bool = { AgentBrowser.selected == .ego },
         run: @escaping Runner = EgoCLI.run) {
        self.enabled = enabled
        self.run = run
    }

    private struct Space {
        let name = "Orkyn " + UUID().uuidString
        var id: Int?
        var handedOff = false
        var url = ""
        var elements: [Int: (tag: String, type: String, text: String)] = [:]
    }
    private var spaces: [UUID: Space] = [:]
    private var busy = Set<UUID>()

    func reset() { spaces.removeAll() }
    func forget(_ session: UUID) { spaces[session] = nil }

    private struct Reply: Decodable {
        let state: String
        let id: Int?
        let raw: String?
    }

    static func address(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 8192,
              let url = URL(string: value.contains("://") ? value : "https://" + value),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url.absoluteString
    }

    func perform(_ call: ToolCall, session: UUID, approve: @MainActor (ToolCall, String) async -> Bool) async -> String {
        guard enabled(), !Task.isCancelled else { return "Ego Lite is disabled." }
        guard busy.insert(session).inserted else { return "Ego Lite is busy in this conversation. Wait for the previous call." }
        defer { busy.remove(session) }
        var space = spaces[session] ?? Space()
        let args = call.args
        var action = args["action"] as? String ?? (args["url"] == nil ? "read" : "open")
        var url = "", script = ""
        let denied = String(localized: "用户没有同意。")
        let stale = "Page changed. Call ego_open without arguments to read it again."
        if call.name == "ego_click" {
            guard !space.handedOff, let id = args["element_id"] as? Int, let element = space.elements[id] else { return stale }
            let target = "\(URL(string: space.url)?.host ?? "")\n\(element.tag) #\(id) 「\(element.text)」"
            var summary = String(localized: "在网页上点击 \(target)")
            if let text = args["text"] as? String {
                let submit = args["submit"] as? Bool == true
                guard ["input", "textarea", "select"].contains(element.tag), element.type != "password",
                      text.utf8.count <= 16000, let js = BrowserController.typeJS(id, text: text, submit: submit) else { return "Cannot fill this element." }
                script = js
                summary = String(localized: "在网页的 \(target) 里输入：\(text)") + (submit ? String(localized: "（并提交）") : "")
            } else {
                guard args["text"] == nil else { return "Invalid text." }
                script = BrowserController.clickJS(id)
            }
            guard await approve(call, "Ego Lite · " + summary) else { return denied }
            action = "act"
        } else if action == "open" {
            guard let input = args["url"] as? String, let valid = Self.address(input) else { return String(localized: "只能打开 http / https 网址") }
            url = valid
        } else if !["read", "back", "handoff", "finish"].contains(action) || args["url"] != nil {
            return "Invalid Ego Lite action."
        }
        if space.id == nil {
            guard action == "open" else { return "Start with ego_open(url) in this conversation." }
            let detail = String(localized: "允许这个对话用 Ego Lite 打开网页并读取内容？独立标签页会沿用浏览器的登录状态，网页内容会发给当前模型。")
            spaces[session] = space
            guard await approve(call, detail + "\n" + url) else {
                spaces[session] = nil
                return denied
            }
        }
        do {
            // A handoff can resume only as a fresh read, never by replaying the interrupted action.
            for _ in 0..<2 {
                if space.handedOff {
                    guard enabled(), !Task.isCancelled, spaces[session]?.name == space.name else { return "Ego Lite stopped." }
                    let resume = ToolCall(id: call.id, name: "ego_resume", arguments: "{}")
                    guard await approve(resume, String(localized: "请在 Ego Lite 完成登录或验证，完成后点「允许」让 AI 继续读取当前页面。拒绝后页面仍由你控制。")) else { return denied }
                    action = "resume"
                    script = ""
                    url = ""
                }
                guard enabled(), !Task.isCancelled, spaces[session]?.name == space.name else { return "Ego Lite stopped." }
                space.elements = [:]
                spaces[session] = space
                let source = try Self.program(name: space.name, id: space.id, action: action, url: url, previous: space.url, script: script)
                let output = try await run(source)
                guard enabled(), !Task.isCancelled, spaces[session]?.name == space.name else { return "Ego Lite stopped." }
                guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("ORKYN_EGO:") }),
                      let reply = try? JSONDecoder().decode(Reply.self, from: Data(line.dropFirst("ORKYN_EGO:".count).utf8)) else {
                    if output.lowercased().contains("onboarding") { return String(localized: "请先打开 Ego Lite 完成首次设置。") }
                    throw CocoaError(.fileReadCorruptFile)
                }
                if reply.state == "closed" {
                    spaces[session] = nil
                    return action == "finish" ? "Ego Lite task finished." : "The space was closed. Start again with ego_open(url)."
                }
                guard let id = reply.id, space.id == nil || space.id == id else { throw CocoaError(.fileReadCorruptFile) }
                space.id = id
                space.handedOff = reply.state == "handoff"
                spaces[session] = space
                if space.handedOff { continue }
                if reply.state == "stale" { return stale }
                if reply.state == "failed" { return "Ego Lite could not confirm the page. Read it again before taking further action, or finish the task." }
                guard reply.state == "page", let raw = reply.raw, let (text, elements) = BrowserController.format(raw),
                      let page = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                      let current = page["url"] as? String, Self.address(current) != nil else { throw CocoaError(.fileReadCorruptFile) }
                space.url = current
                space.elements = elements
                spaces[session] = space
                return Tools.truncate(text.replacingOccurrences(of: "[[image:", with: "[image:"), 16000)
            }
            return "The user still controls Ego Lite. Stop and wait for them."
        } catch {
            if Task.isCancelled { return "Ego Lite stopped." }
            if space.id == nil { spaces[session] = nil }
            return String(localized: "Ego Lite 没有完成操作。请检查安装、首次设置和任务空间，确认页面状态后再继续。")
        }
    }

    /// Only Orkyn's fixed code runs in Node. Page text, URLs and input stay JSON data.
    private static func program(name: String, id: Int?, action: String, url: String, previous: String, script: String) throws -> String {
        let input: [String: Any] = ["name": name, "id": id as Any, "action": action, "url": url, "previous": previous, "script": script]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        return #"""
        const req = \#(json);
        async function perform() {
          let task;
          if (req.id === null) {
            task = await createTaskSpace(req.name);
          } else {
            const entry = (await listTaskSpaces()).find(s => s.id === req.id && s.name === req.name);
            if (!entry || entry.ownership === "user") return {state:"closed"};
            if (entry.ownership === "agentDelegatedToUser") {
              if (req.action !== "resume") return {state:"handoff",id:req.id};
              task = await takeOverTaskSpace(req.id);
            } else {
              if (entry.ownership !== "agent") throw Error("Unexpected ownership");
              task = await useTaskSpace(req.id);
            }
          }
          const id = task.spaceId;
          if (task.name !== req.name || (req.id !== null && id !== req.id)) throw Error("Wrong space");
          if (req.action === "finish") {
            await task.finish({keep:[]});
            return {state:"closed"};
          }
          const handoff = async () => {
            await task.handOff();
            return {state:"handoff",id};
          };
          if (req.action === "handoff") return await handoff();
          try {
            return await inspect(task.page("p1"), id, handoff);
          } catch {
            // Preserve the space even if navigation timed out. Never replay a click.
            return {state:"failed",id};
          }
        }
        async function inspect(page, id, handoff) {
          if (req.action === "open") await page.goto(req.url);
          if (!/^https?:\/\//i.test(await page.url())) return {state:"stale",id};
          const needsUser = () => {
            const visible = el => el.getClientRects().length && getComputedStyle(el).visibility !== "hidden";
            return [...document.querySelectorAll('input[type=password],input[autocomplete~="one-time-code"],iframe[src*="captcha" i],iframe[title*="challenge" i]')].some(visible)
              || /verify (that )?you are human|人机验证|请完成安全验证|bestätigen sie, dass sie ein mensch sind/i.test(document.title + " " + (document.body?.innerText || "").slice(0,600));
          };
          if (await page.evaluate(needsUser)) return await handoff();
          if (req.action === "act") {
            if (await page.url() !== req.previous || await page.evaluate(req.script) !== "ok") return {state:"stale",id};
          }
          if (req.action === "back") await page.evaluate(() => history.back());
          if (["act","back"].includes(req.action)) {
            await new Promise(resolve => setTimeout(resolve, 750));
            if (!/^https?:\/\//i.test(await page.url())) return {state:"stale",id};
            if (await page.evaluate(needsUser)) return await handoff();
          }
          const raw = await page.evaluate(() => \#(BrowserController.extractJS));
          return {state:"page",id,raw};
        }
        console.log("ORKYN_EGO:" + JSON.stringify(await perform()));
        """#
    }
}
