import AppKit
import CryptoKit
import SwiftUI
import ToolulaCore
import WebKit

/// Embedded multi-profile browser tab with accessibility snapshot inspection and user annotations.
struct EmbeddedBrowserView: View {
    let tabId: UUID
    let leafId: UUID
    let pageId: String
    let profileId: String
    let initialURL: String
    @ObservedObject var workbench: WorkbenchState

    @StateObject private var controller = EmbeddedBrowserController()
    @State private var urlInput = ""
    @State private var showAnnotations = false
    @State private var showSnapshot = false
    @State private var showLog = false
    @StateObject private var design = DesignInspector()
    @State private var newNote = ""
    @State private var annotations: [BrowserAnnotation] = []
    @State private var snapshotLines: [String] = []

    #if TOOLULA_SELFTEST
    static let testNotes = Notification.Name("EmbeddedBrowserView.testNotes")
    #endif

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            PaneLine()
            GeometryReader { proxy in
                let compact = proxy.size.width < 630
                let columns = compact ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                columns {
                    EmbeddedWebViewRepresentable(webView: controller.webView)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if design.active || showSnapshot || showAnnotations || showLog {
                        PaneLine()
                        Group {
                            if design.active {
                                DesignPanel(inspector: design) { agent, draft in
                                    workbench.openAgent(agent, inLeaf: leafId, draft: draft)
                                }
                            } else if showLog {
                                BrowserLogPanel(log: controller.log, reload: { controller.webView.reload() }) { agent in
                                    workbench.openAgent(agent, inLeaf: leafId, draft: controller.log.draft(url: urlInput))
                                }
                            } else if showSnapshot { snapshotDrawer }
                            else { annotationsDrawer }
                        }.frame(width: compact ? nil : showLog && !design.active ? 380 : 284, height: compact ? min(300, proxy.size.height * 0.48) : nil)
                    }
                }
            }
        }
        .onDisappear { design.stop() }
        .onChange(of: controller.isLoading) { _, loading in
            if loading { design.stop(); snapshotLines = [] }
            else if showSnapshot { captureSnapshot() }
        }
        #if TOOLULA_SELFTEST
        .onReceive(NotificationCenter.default.publisher(for: Self.testNotes)) { _ in showAnnotations = true }
        .task {
            guard SelfTest.isActive, CommandLine.arguments.contains("--design-test") else { return }
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(100))
                if controller.webView.title == "PhotoShelf" && !controller.isLoading { break }
            }
            if CommandLine.arguments.contains("--log-test") {
                showLog = true
                try? await Task.sleep(for: .milliseconds(400))
                controller.log.run("console.log('Import ready', {photos: 212}); console.warn('Folder is empty'); setTimeout(() => missingFunction(), 0); document.title")
                return
            }
            design.start(controller.webView)
            try? await Task.sleep(for: .milliseconds(350))
            _ = try? await controller.webView.evaluateJavaScript("document.querySelector('button').click()")
            try? await Task.sleep(for: .milliseconds(300))
            design.preview(.rounder)
            try? await Task.sleep(for: .milliseconds(180))
            if let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               let item = design.sample, item.modified {
                let draft = item.draft(note: "请调整导入按钮的圆角")
                try? draft.write(toFile: home + "/design.txt", atomically: true, encoding: .utf8)
                if CommandLine.arguments.contains("--design-draft") {
                    design.stop()
                    workbench.openAgent(.codex, inLeaf: leafId, draft: draft)
                }
            }
        }
        #endif
        .onAppear {
            controller.configure(pageId: pageId, profileId: profileId, initialURL: initialURL) { url, title in
                urlInput = url
                workbench.updateBrowserURL(tabId: tabId, inLeaf: leafId, url: url, title: title)
            }
            urlInput = initialURL
            loadAnnotations()
        }
        .onDisappear { if workbench.hasBrowserTab(pageId) { BrowserMemory.save(pageId) } }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button { controller.webView.goBack() } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(!controller.canGoBack)
            .accessibilityLabel(Text("后退"))

            Button { controller.webView.goForward() } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(!controller.canGoForward)
            .accessibilityLabel(Text("前进"))

            Button { controller.webView.reload() } label: {
                Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(Text("刷新网页"))

            TextField("输入网址…", text: $urlInput)
                .softField()
                .font(.caption)
                .onSubmit { controller.navigate(to: urlInput) }

            Menu {
                ForEach(workbench.browserProfiles) { profile in
                    Button {
                        design.stop()
                        controller.switchProfile(profile.id, currentURL: urlInput)
                    } label: {
                        Text(verbatim: profile.name + (profile.id == controller.activeProfileId ? " ✓" : ""))
                    }
                }
                Divider()
                Button("新建隔离配置") {
                    workbench.addBrowserProfile(name: "Profile \(workbench.browserProfiles.count + 1)")
                }
            } label: {
                Label(controller.activeProfileId, systemImage: "person.crop.circle")
                    .font(.caption)
            }
            .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
            .fixedSize()
            .help(Text("浏览器配置文件"))

            Button {
                showAnnotations = false
                showSnapshot = false
                showLog = false
                if design.active { design.stop() }
                else { design.start(controller.webView) }
            } label: {
                Image(systemName: "cursorarrow.rays")
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(controller.isLoading)
            .foregroundStyle(design.active ? PelorusTheme.accent : .secondary)
            .accessibilityLabel(Text("设计选取模式"))
            .help(Text("设计选取模式：在页面上点击元素并读取样式"))

            Button {
                design.stop()
                showAnnotations = false
                showLog = false
                showSnapshot.toggle()
                if showSnapshot { captureSnapshot() }
            } label: {
                Image(systemName: "viewfinder")
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .foregroundStyle(showSnapshot ? PelorusTheme.accent : .secondary)
            .accessibilityLabel(Text("页面元素快照"))
            .help(Text("页面元素快照"))

            Button {
                design.stop()
                showSnapshot = false
                showLog = false
                showAnnotations.toggle()
                if showAnnotations { loadAnnotations() }
            } label: {
                Image(systemName: "note.text")
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .foregroundStyle(showAnnotations ? PelorusTheme.accent : .secondary)
            .accessibilityLabel(Text("页面批注"))
            .help(Text("页面批注"))

            BrowserLogButton(log: controller.log, on: showLog) {
                design.stop()
                showSnapshot = false
                showAnnotations = false
                showLog.toggle()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(PelorusTheme.sidebar)
    }

    private var snapshotDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("页面元素").font(.headline)
                Spacer()
                Button { captureSnapshot() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("刷新快照"))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(snapshotLines, id: \.self) { line in
                        Text(verbatim: line)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(12)
        .background(PelorusTheme.sidebar)
    }

    private var annotationsDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("页面批注").font(.headline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(annotations) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.note).font(.callout)
                            Text(verbatim: item.url).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .pelorusCard(elevated: true, cornerRadius: 10)
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("记下页面问题或修改意见…", text: $newNote)
                    .softField()
                    .font(.caption)
                    .onSubmit(saveAnnotation)
                Button("添加", action: saveAnnotation)
                    .buttonStyle(.studioSoft).controlSize(.small)
                    .disabled(newNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(PelorusTheme.sidebar)
    }

    private func loadAnnotations() {
        annotations = (try? CoreBridge.shared.database?.listBrowserAnnotations(pageId: pageId)) ?? []
    }

    private func saveAnnotation() {
        let trimmed = newNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let db = CoreBridge.shared.database else { return }
        let note = BrowserAnnotation(pageId: pageId, url: urlInput, note: trimmed)
        try? db.addBrowserAnnotation(note)
        newNote = ""
        loadAnnotations()
    }

    private func captureSnapshot() {
        let js = """
        (() => {
            const els = Array.from(document.querySelectorAll('a,button,input,textarea,select,[role="button"]'));
            return els.slice(0, 80).map((el, i) => {
                const tag = el.tagName.toLowerCase();
                const label = el.getAttribute('aria-label') || el.placeholder || '';
                const txt = (el.matches('input,textarea,select,[contenteditable]') ? label : el.innerText || label).trim().replace(/\\s+/g, ' ').slice(0, 50);
                return `@e${i+1} <${tag}> ${txt}`;
            });
        })()
        """
        controller.webView.evaluateJavaScript(js) { res, _ in
            Task { @MainActor in
                snapshotLines = (res as? [String]) ?? []
            }
        }
    }
}

/// Shows how many problems the page has, also while the panel is closed.
private struct BrowserLogButton: View {
    @ObservedObject var log: BrowserLog
    let on: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 3) {
                Image(systemName: "ladybug")
                if log.problems > 0 { Text(verbatim: String(log.problems)).font(.caption2.monospacedDigit()).foregroundStyle(PelorusTheme.danger) }
            }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .foregroundStyle(on ? PelorusTheme.accent : .secondary)
        .accessibilityLabel(Text("网页错误和请求"))
        .help(Text("网页错误和请求。右键网页选“检查元素”可打开完整的检查器。"))
    }
}

@MainActor
final class EmbeddedBrowserController: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var activeProfileId = "default"
    @Published var webView: WKWebView
    let log = BrowserLog()

    private var onNavigate: ((String, String?) -> Void)?

    override init() {
        self.webView = Self.make(.default())
        super.init()
        self.webView.navigationDelegate = self
        log.attach(webView)
    }

    /// The complete inspector of WebKit is in the context menu, under "Inspect Element", and in Safari's Develop menu.
    private static func make(_ store: WKWebsiteDataStore) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.isInspectable = true
        return view
    }

    private var pageId = ""

    func configure(pageId: String, profileId: String, initialURL: String, onNavigate: @escaping (String, String?) -> Void) {
        self.onNavigate = onNavigate
        self.pageId = pageId
        if activeProfileId != profileId {
            switchProfile(profileId, currentURL: initialURL, restoring: true)
        } else if webView.url == nil {
            open(initialURL, restoring: true)
        }
        // Otherwise the page is still open, for example after a look at the settings. Loading it again would lose what was typed there.
    }

    private func open(_ url: String, restoring: Bool) {
        BrowserMemory.watch(webView, pageId)
        if !restoring || !BrowserMemory.restore(webView, pageId) { navigate(to: url) }
    }

    func switchProfile(_ profileId: String, currentURL: String, restoring: Bool = false) {
        activeProfileId = profileId
        let next = Self.make(profileId == "default" ? .default() : WKWebsiteDataStore(forIdentifier: Self.deterministicUUID(for: profileId)))
        next.navigationDelegate = self
        self.webView = next
        log.attach(next)
        open(currentURL, restoring: restoring)
    }

    func navigate(to raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        #if TOOLULA_SELFTEST
        if SelfTest.isActive && CommandLine.arguments.contains("--design-test") {
            webView.loadHTMLString("""
                <title>PhotoShelf</title>
                <style>
                body {font:16px -apple-system;padding:8%;color:#213638;background:#f8faf8}
                section {padding:32px;border:1px solid #d6e0df;background:white;border-radius:20px}
                small {color:#287168;font-weight:bold} h1 {font-size:30px}
                p {color:#647675;line-height:1.55}
                button {font:600 16px -apple-system;background:#226c64;color:white;padding:12px 24px;border:0;border-radius:8px;margin:12px 0}
                </style>
                <section><small>PHOTOSHELF</small><h1>导入照片</h1>
                <p>从文件夹选择照片，自动跳过已导入的项目。</p><button>选择文件夹</button></section>
                """, baseURL: nil)
            return
        }
        #endif
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: normalized) else { return }
        webView.load(URLRequest(url: url))
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isLoading = true
        syncNavState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === self.webView { log.clear() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if webView === self.webView, response.isForMainFrame, let answer = response.response as? HTTPURLResponse, let url = answer.url?.absoluteString {
            log.answered(String(url.prefix { $0 != "#" }), answer.statusCode)
        }
        return response.canShowMIMEType ? .allow : .cancel
    }

    /// A page that does not open says why. Stopping it is no problem.
    private func report(_ error: Error) {
        let error = error as NSError
        guard !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled), !(error.domain == "WebKitErrorDomain" && error.code == 102) else { return }
        log.add(.error, error.localizedDescription, (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String) ?? "")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isLoading = false
        syncNavState()
        if let url = webView.url?.absoluteString {
            onNavigate?(url, webView.title)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        isLoading = false
        syncNavState()
        report(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        isLoading = false
        syncNavState()
        report(error)
    }

    private func syncNavState() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    private static func deterministicUUID(for profileId: String) -> UUID {
        let digest = SHA256.hash(data: Data("toolula-browser-profile:\(profileId)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

private struct EmbeddedWebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        embed(webView, into: container)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if webView.superview !== nsView {
            nsView.subviews.forEach { $0.removeFromSuperview() }
            embed(webView, into: nsView)
        }
    }

    private func embed(_ wv: WKWebView, into container: NSView) {
        wv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            wv.topAnchor.constraint(equalTo: container.topAnchor),
            wv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}
