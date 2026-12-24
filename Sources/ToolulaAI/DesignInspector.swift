import WebKit
import SwiftUI
import ToolulaCore

/// Only visual properties cross from WebKit into an agent draft. No DOM text or form contents.
struct DesignSample: Decodable, Equatable {
    let path: String
    let size: String
    let color: String
    let background: String
    let fontSize: Double
    let radius: String
    let padding: String
    let margin: String
    let display: String
    let modified: Bool

    func draft(note: String) -> String {
        let request = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let task = request.isEmpty ? String(localized: "请在当前项目中找到这个页面元素，分析布局并提出修改方案。") : request
        let label = modified ? String(localized: "本地预览样式") : String(localized: "当前样式")
        return """
        \(task)

        \(label)
        \(path)
        \(size) · display: \(display)
        color: \(color)
        background-color: \(background)
        font-size: \(fontSize)px
        border-radius: \(radius)
        padding: \(padding)
        margin: \(margin)
        """
    }
}

@MainActor
final class DesignInspector: NSObject, ObservableObject, WKScriptMessageHandler {
    @Published private(set) var sample: DesignSample?
    @Published private(set) var active = false
    @Published private(set) var failed = false
    private weak var browser: WKWebView?
    private var channel = ""
    private static let world = WKContentWorld.world(name: "OrkynDesign")

    func start(_ view: WKWebView) {
        stop()
        active = true
        failed = false
        browser = view
        channel = "orkyn" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let name = channel
        view.configuration.userContentController.add(self, contentWorld: Self.world, name: name)
        view.callAsyncJavaScript(Self.install, arguments: ["channel": name], in: nil, in: Self.world) { [weak self] result in
            guard let self, self.channel == name else { return }
            if case .failure = result { self.failed = true }
        }
    }

    func stop() {
        if let browser {
            browser.configuration.userContentController.removeScriptMessageHandler(forName: channel, contentWorld: Self.world)
            browser.evaluateJavaScript("globalThis.orkynDesign?.stop()", in: nil, in: Self.world, completionHandler: nil)
        }
        browser = nil
        channel = ""
        active = false
        sample = nil
        failed = false
    }

    enum Change: String { case larger, smaller, rounder, sharper, restore }

    func preview(_ change: Change) {
        guard let browser, sample != nil else { return }
        let name = channel
        browser.callAsyncJavaScript("globalThis.orkynDesign?.preview(action)", arguments: ["action": change.rawValue],
                                    in: nil, in: Self.world) { [weak self] result in
            guard let self, self.channel == name else { return }
            if case .failure = result { self.failed = true }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard active, message.name == channel, message.webView === browser, message.frameInfo.isMainFrame,
              let text = message.body as? String, text.utf8.count < 4096 else { return }
        sample = try? JSONDecoder().decode(DesignSample.self, from: Data(text.utf8))
        failed = sample == nil
    }

    // The isolated content world keeps callbacks out of the page's JavaScript context.
    private static let install = #"""
    globalThis.orkynDesign?.stop();
    const bridge = window.webkit.messageHandlers[channel];
    const box = document.createElement('div');
    box.setAttribute('aria-hidden', 'true');
    box.style.cssText = 'position:fixed;z-index:2147483647;pointer-events:none;display:none;outline:2px solid #30998b;background:rgba(48,153,139,.09);box-sizing:border-box';
    document.documentElement.appendChild(box);
    let selected = null, hovered = null;
    const edits = new Map();
    let originalStyle, lastPreview;
    const corners = ['border-top-left-radius','border-top-right-radius','border-bottom-right-radius','border-bottom-left-radius'];
    function draw() {
        const node = hovered || selected;
        if (!node?.isConnected) { box.style.display='none'; return; }
        const rect = node.getBoundingClientRect();
        Object.assign(box.style, {display:'block', left:rect.x+'px', top:rect.y+'px',
            width:rect.width+'px', height:rect.height+'px'});
    }
    function restore() {
        if (!edits.size) return;
        // Restore shorthands and absence of an inline style exactly, unless the page has edited it too.
        if (originalStyle !== undefined && selected.getAttribute('style') === lastPreview) {
            if (originalStyle === null) selected.removeAttribute('style');
            else selected.setAttribute('style',originalStyle);
            edits.clear();
            return;
        }
        for (const [key, prev] of edits) {
            if (selected.style.getPropertyValue(key) !== prev.ours || selected.style.getPropertyPriority(key) !== 'important') continue;
            if (prev.value) selected.style.setProperty(key, prev.value, prev.priority);
            else selected.style.removeProperty(key);
        }
        edits.clear();
    }
    function report() {
        if (!selected?.isConnected) { bridge.postMessage('null'); draw(); return; }
        const r = selected.getBoundingClientRect(), css = getComputedStyle(selected);
        const parts = [];
        for (let node = selected; node && parts.length < 10; node = node.parentElement) {
            const tag = node.localName.toLowerCase();
            if (tag === 'html') break;
            const index = node.parentElement ? Array.prototype.indexOf.call(node.parentElement.children,node)+1 : 1;
            parts.unshift((/^[a-z][a-z0-9-]{0,47}$/.test(tag) ? tag : '*')+':nth-child('+index+')');
        }
        bridge.postMessage(JSON.stringify({path:parts.join(' > '),size:Math.round(r.width)+' × '+Math.round(r.height)+' px',
            color:css.color,background:css.backgroundColor,fontSize:parseFloat(edits.get('font-size')?.ours || css.fontSize)||0,
            radius:edits.get(corners[0])?.ours || css.borderTopLeftRadius,
            padding:css.padding,margin:css.margin,display:css.display,modified:edits.size>0}));
        draw();
    }
    function preview(action) {
        if (!selected?.isConnected) { report(); return; }
        if (action === 'restore') { restore(); report(); return; }
        const font = action === 'larger' || action === 'smaller';
        const style = selected.style;
        const props = font ? ['font-size'] : corners;
        if (!edits.size) originalStyle = selected.getAttribute('style');
        else if (selected.getAttribute('style') !== lastPreview) originalStyle = undefined;
        const current = edits.get(props[0])?.ours || getComputedStyle(selected)[font ? 'fontSize' : 'borderTopLeftRadius'];
        const value = (parseFloat(current)||0) + (action==='larger'?1:action==='smaller'?-1:action==='rounder'?2:-2);
        for (const prop of props) {
            if (!edits.has(prop)) edits.set(prop, {value:style.getPropertyValue(prop),priority:style.getPropertyPriority(prop)});
            style.setProperty(prop,Math.min(256,Math.max(font?1:0,value))+'px','important');
            edits.get(prop).ours = style.getPropertyValue(prop);
        }
        lastPreview = selected.getAttribute('style');
        report();
    }
    function move(e) { hovered = e.target; draw(); }
    function leave() { hovered = null; draw(); }
    function intercept(e) {
        e.preventDefault(); e.stopImmediatePropagation();
        if (e.type !== 'click' || !(e.target instanceof Element)) return;
        restore(); selected = e.target; hovered = null; report();
    }
    const blocked = ['pointerdown','pointerup','mousedown','mouseup','click','dblclick','auxclick','submit'];
    for (const type of blocked) window.addEventListener(type,intercept,true);
    window.addEventListener('mousemove',move,true);
    document.addEventListener('mouseleave',leave,true);
    window.addEventListener('scroll',draw,true);
    window.addEventListener('resize',draw,true);
    function stop() {
        restore(); box.remove();
        for (const type of blocked) window.removeEventListener(type,intercept,true);
        window.removeEventListener('mousemove',move,true);
        document.removeEventListener('mouseleave',leave,true);
        window.removeEventListener('scroll',draw,true);
        window.removeEventListener('resize',draw,true);
        delete globalThis.orkynDesign;
    }
    globalThis.orkynDesign = {stop,preview};
    """#
}

struct DesignPanel: View {
    @ObservedObject var inspector: DesignInspector
    let open: (NativeAgent, String) -> Void
    @State private var note = ""

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("设计选取模式", systemImage: "cursorarrow.rays").font(.headline)
                Spacer()
                Button { inspector.stop() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("关闭")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let item = inspector.sample, !inspector.failed {
                        Text(verbatim: item.path).font(.caption.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: item.size + " · " + item.display).font(.headline).foregroundStyle(PelorusTheme.accentText)
                        VStack(alignment: .leading, spacing: 6) {
                            property("color", item.color)
                            property("background", item.background)
                            property("padding", item.padding)
                            property("margin", item.margin)
                        }.padding(12).background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                        HStack {
                            Text("本地预览样式").font(.headline)
                            Spacer()
                            Button("还原") { inspector.preview(.restore) }.buttonStyle(.studioSoft).controlSize(.small).disabled(!item.modified)
                        }
                        adjust("font-size", String(format: "%.1f px", item.fontSize), .smaller, .larger)
                        adjust("border-radius", item.radius, .sharper, .rounder)
                        Text("切换元素或关闭面板会还原预览。").foregroundStyle(PelorusTheme.subtle).font(.caption)
                        PaneLine()
                        TextField("描述希望调整的地方…", text: $note, axis: .vertical)
                            .lineLimit(2...5).softField()
                        Menu {
                            ForEach(AgentPreferences.offered, id: \.self) { agent in
                                Button {
                                    guard let current = inspector.sample, !inspector.failed else { return }
                                    let draft = current.draft(note: note)
                                    inspector.stop()
                                    open(agent, draft)
                                } label: { Text(verbatim: agent.name) }
                            }
                        } label: { Label("创建 Agent 草稿", systemImage: "square.and.pencil") }
                    } else {
                        Text(inspector.failed ? String(localized: "无法读取样式，请重新选取元素。") :
                                String(localized: "在网页上点击一个元素，查看尺寸、颜色和间距。"))
                            .foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onChange(of: inspector.sample?.path) { old, new in if old != new { note = "" } }
        .padding(12).background(PelorusTheme.sidebar)
    }

    private func property(_ name: String, _ value: String) -> some View {
        HStack {
            Text(verbatim: name).foregroundStyle(PelorusTheme.subtle)
            Spacer()
            Text(verbatim: value).textSelection(.enabled)
        }.font(.caption.monospaced())
    }

    private func adjust(_ property: String, _ value: String, _ minus: DesignInspector.Change, _ plus: DesignInspector.Change) -> some View {
        HStack {
            Text(verbatim: property).font(.caption.monospaced())
            Spacer()
            Text(verbatim: value).monospacedDigit()
            Button { inspector.preview(minus) } label: { Image(systemName: "minus") }
                .accessibilityLabel(Text(verbatim: property + " −"))
            Button { inspector.preview(plus) } label: { Image(systemName: "plus") }
                .accessibilityLabel(Text(verbatim: property + " +"))
        }.controlSize(.small)
    }
}
