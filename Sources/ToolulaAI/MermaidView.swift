import SwiftUI
import WebKit

/// Draws Mermaid diagrams with the library in the app. One hidden page without network or scripts of its own does all the work,
/// and the result is kept as a vector image, so a long chat does not carry a web view for each diagram.
@MainActor
final class MermaidRenderer: NSObject, WKNavigationDelegate {
    static let shared = MermaidRenderer()
    struct Failure: LocalizedError { let errorDescription: String? }
    static let limit = 50_000

    /// Tests run without an app bundle.
    var library = Bundle.main.url(forResource: "mermaid.min", withExtension: "js")
    private var web: WKWebView?
    private var ready: CheckedContinuation<Void, Error>?
    private var line: Task<Void, Never>?
    private let done = NSCache<NSString, NSImage>()
    private static let world = WKContentWorld.world(name: "OrkynMermaid")

    static func handles(_ language: String) -> Bool { ["mermaid", "mmd"].contains(language.lowercased()) }

    func image(_ code: String, dark: Bool) async throws -> NSImage {
        let key = "\(dark)\n\(code)" as NSString
        if let image = done.object(forKey: key) { return image }
        guard code.utf8.count <= Self.limit else { throw Failure(errorDescription: String(localized: "图表太大，无法显示。")) }
        // One after another: they share the page.
        let before = line
        let work = Task { () throws -> NSImage in
            await before?.value
            try Task.checkCancellation()
            if let image = done.object(forKey: key) { return image }
            let image = try await draw(code, dark: dark)
            done.setObject(image, forKey: key)
            return image
        }
        line = Task { _ = try? await work.value }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private func draw(_ code: String, dark: Bool) async throws -> NSImage {
        // A diagram that never ends is stopped with its page.
        let watch = Task { [weak self] in
            try await Task.sleep(for: .seconds(15))
            self?.drop(Failure(errorDescription: String(localized: "图表太复杂，绘制超时。")))
        }
        defer { watch.cancel() }
        let page = try await open()
        let size: [Double]
        do {
            guard let found = try await page.callAsyncJavaScript(Self.script, arguments: ["code": code, "dark": dark], in: nil, contentWorld: Self.world) as? [Double],
                  found.count == 2, found.allSatisfy({ $0.isFinite && $0 >= 1 && $0 <= 12_000 }) else { throw Failure(errorDescription: String(localized: "图表太大，无法显示。")) }
            size = found
        } catch let failure as Failure { throw failure }
        catch {
            guard web === page else { throw Failure(errorDescription: String(localized: "图表太复杂，绘制超时。")) }
            let text = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            throw Failure(errorDescription: String(text.prefix(400)))
        }
        page.frame.size = CGSize(width: size[0], height: size[1])
        let options = WKPDFConfiguration()
        options.rect = CGRect(x: 0, y: 0, width: size[0], height: size[1])
        options.allowTransparentBackground = true
        let data = try await page.pdf(configuration: options)
        guard let image = NSImage(data: data) else { throw Failure(errorDescription: String(localized: "图表太大，无法显示。")) }
        return image
    }

    private func open() async throws -> WKWebView {
        if let web { return web }
        guard let library, let source = try? String(contentsOf: library, encoding: .utf8) else { throw Failure(errorDescription: String(localized: "图表组件缺失，请重新安装 Orkyn。")) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Self.world))
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), configuration: config)
        page.navigationDelegate = self
        web = page
        try await withCheckedThrowingContinuation { (wait: CheckedContinuation<Void, Error>) in
            ready = wait
            page.loadHTMLString("""
                <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
                <style>html,body{margin:0;background:transparent}#out{display:inline-block}#out svg{display:block}</style><div id="out"></div>
                """, baseURL: nil)
        }
        return page
    }

    private func drop(_ error: Error) {
        web?.navigationDelegate = nil
        web = nil
        ready?.resume(throwing: error)
        ready = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ready?.resume(); ready = nil }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { drop(Failure(errorDescription: String(localized: "图表太复杂，绘制超时。"))) }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.navigationType == .other && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }

    /// The colors follow Orkyn's. "strict" turns labels into plain text and disables links.
    private static let script = """
        const out = document.getElementById('out');
        out.replaceChildren();
        const c = dark ? {background:'#1B1C1F',primaryColor:'#263B38',primaryBorderColor:'#8FD8C7',primaryTextColor:'#F1F3F3',lineColor:'#9AA5A3',secondaryColor:'#2F3136',tertiaryColor:'#24262A'}
                       : {background:'#FCFDFE',primaryColor:'#DFEEEA',primaryBorderColor:'#2F6F66',primaryTextColor:'#1D2322',lineColor:'#5E6B69',secondaryColor:'#EFF1F2',tertiaryColor:'#F6F7F8'};
        mermaid.initialize({startOnLoad:false, securityLevel:'strict', suppressErrorRendering:true, theme:'base', darkMode:dark, themeVariables:{...c, darkMode:dark, fontSize:'14px'},
            fontFamily:'-apple-system, system-ui, sans-serif', flowchart:{useMaxWidth:false}, sequence:{useMaxWidth:false}, gantt:{useMaxWidth:false, useWidth:900}, class:{useMaxWidth:false}, state:{useMaxWidth:false},
            er:{useMaxWidth:false}, pie:{useMaxWidth:false}, journey:{useMaxWidth:false}, gitGraph:{useMaxWidth:false}, mindmap:{useMaxWidth:false}, timeline:{useMaxWidth:false}});
        const made = await mermaid.render('diagram', code);
        out.innerHTML = made.svg;
        const svg = out.querySelector('svg'), box = svg.viewBox.baseVal;
        if (box && box.width) { svg.style.maxWidth = 'none'; svg.setAttribute('width', box.width); svg.setAttribute('height', box.height); }
        const r = svg.getBoundingClientRect();
        return [Math.ceil(r.width), Math.ceil(r.height)];
        """
}

/// A diagram, with its source one click away. While an answer is still being written the source stays visible.
struct MermaidView: View {
    let code: String
    /// Fills the pane, instead of a place inside a text.
    var page = false
    @Environment(\.colorScheme) private var scheme
    @State private var image: NSImage?
    @State private var problem: String?
    @State private var source = false

    private struct Wish: Hashable { let code: String, dark: Bool }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let image, !source {
                GeometryReader { space in
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image).resizable().interpolation(.high)
                            .frame(width: size(image, space.size.width).width, height: size(image, space.size.width).height)
                            .padding(16).frame(minWidth: space.size.width, minHeight: space.size.height)
                            .accessibilityLabel(Text("Mermaid 图表"))
                    }
                }
                .frame(height: page ? nil : min(image.size.height, 460) + 32)
                .frame(maxWidth: .infinity, maxHeight: page ? .infinity : nil)
                .background(page ? .clear : Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
            } else if page, problem == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { CodeBlockView(lang: "mermaid", code: code).padding(page ? 20 : 0) }
            if let problem {
                Label { Text(verbatim: problem).lineLimit(4).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .font(.caption).foregroundStyle(PelorusTheme.amber).padding(.horizontal, page ? 20 : 0)
                if page { Spacer() }
            } else if image != nil, !page {
                HStack {
                    Button(source ? "看图表" : "看源码") { source.toggle() }
                    Button("复制图片") { copy() }
                }
                .buttonStyle(.studioSoft).controlSize(.small)
            }
        }
        .task(id: Wish(code: code, dark: scheme == .dark)) {
            try? await Task.sleep(for: .milliseconds(image == nil ? 250 : 400))
            guard !Task.isCancelled else { return }
            do {
                let made = try await MermaidRenderer.shared.image(code, dark: scheme == .dark)
                guard !Task.isCancelled else { return }
                (image, problem) = (made, nil)
            } catch {
                guard !Task.isCancelled else { return }
                (image, problem) = (nil, error.localizedDescription)
            }
        }
    }

    /// Never larger than drawn, and never so small that nobody can read it.
    private func size(_ image: NSImage, _ width: CGFloat) -> CGSize {
        let scale = min(1, max((width - 32) / image.size.width, 0.6))
        return CGSize(width: image.size.width * scale, height: image.size.height * scale)
    }

    private func copy() {
        guard let image else { return }
        // As pixels at double size, because many programs cannot take a vector picture.
        let size = image.size, scale = min(2, 8000 / max(size.width, size.height))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        (scheme == .dark ? NSColor(white: 0.11, alpha: 1) : .white).setFill()
        NSRect(origin: .zero, size: size).fill()
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(png, forType: .png)
    }
}
