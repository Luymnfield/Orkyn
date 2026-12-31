import AppKit
import SwiftUI
import ToolulaCore

import SwiftTerm
struct TerminalPaneView: View {
    let handle: String
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState

    @State private var surface: TerminalSurface?
    @State private var running = true
    @State private var quickCommand = ""
    @State private var offersAgain = false

    private var session: TerminalSession? {
        TerminalManager.shared.session(handle: handle)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            PaneLine()
            if let surface {
                TerminalCanvas(surface: surface)
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PelorusTheme.canvas)
            } else {
                Text("终端会话不可用").foregroundStyle(PelorusTheme.subtle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            PaneLine()
            if offersAgain, let old = session?.restored, let name = old.agent.flatMap(NativeAgent.init)?.name ?? old.command {
                RunAgainBar(name: name) {
                    offersAgain = false
                    if let agent = old.agent.flatMap(NativeAgent.init) { workbench.startAgent(agent) } else { session?.write(name, enter: true) }
                } dismiss: { offersAgain = false }
                PaneLine()
            }
            commandBar
        }
        .task(id: handle) {
            guard let session = session ?? workbench.restoreTerminal(handle, in: worktree) else { surface = nil; running = false; return }
            surface = TerminalSurface.display(for: session)
            running = session.info.running
            offersAgain = session.restored != nil && !session.used
            while running && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled { running = session.info.running }
                if offersAgain, session.used { offersAgain = false }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(running ? PelorusTheme.live : PelorusTheme.subtle)
                .frame(width: 7, height: 7)
            Text(verbatim: session?.title ?? handle)
                .font(.caption.monospaced())
                .foregroundStyle(PelorusTheme.subtle)
            if !running {
                Text("已结束")
                    .font(.caption2)
                    .foregroundStyle(PelorusTheme.amber)
            }

            if !workbench.listeningPorts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(workbench.listeningPorts) { port in
                            Button {
                                workbench.openBrowserTab(url: "http://127.0.0.1:\(port.port)")
                            } label: {
                                Label(":\(port.port)", systemImage: "globe")
                                    .font(.caption2.monospaced())
                            }
                            .buttonStyle(.studioSoft)
                            .controlSize(.mini)
                            .help(Text("在内置浏览器中打开 :\(String(port.port))"))
                        }
                    }
                }
            }

            Spacer()

            Button {
                session?.interrupt()
            } label: {
                Image(systemName: "stop.circle")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(Text("发送中断 Ctrl+C"))
            .help(Text("发送中断 Ctrl+C"))

            Button {
                surface?.clear()
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(Text("清空屏幕"))
            .help(Text("清空屏幕"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(PelorusTheme.sidebar)
    }

    private var commandBar: some View {
        HStack(spacing: 8) {
            Text(verbatim: "$")
                .font(.caption.monospaced().bold())
                .foregroundStyle(PelorusTheme.accentText)
            TextField("输入命令…", text: $quickCommand)
                .textFieldStyle(.plain)
                .font(.callout.monospaced())
                .onSubmit {
                    guard !quickCommand.isEmpty else { return }
                    session?.write(quickCommand, enter: true)
                    quickCommand = ""
                }
            Button("发送") {
                session?.write(quickCommand, enter: true)
                quickCommand = ""
            }
            .controlSize(.small)
            .disabled(quickCommand.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(PelorusTheme.sidebar)
    }

}

/// The session owns this surface through the display callback. Switching tabs
/// reattaches the existing view without replaying escape sequences or losing history.
@MainActor
final class TerminalSurface: NSObject, TerminalViewDelegate {
    private static let surfaces = NSMapTable<TerminalSession, TerminalSurface>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .weakMemory)
    private weak var session: TerminalSession?
    private var appearance: ColorScheme?
    private var palette: PluginPalette?

    func updateColors(_ scheme: ColorScheme, palette: PluginPalette? = nil) {
        guard appearance != scheme || self.palette != palette else { return }
        self.palette = palette
        appearance = scheme
        let colors: [UInt32] = scheme == .light
            ? [0x202B2E, 0xAD3C46, 0x227354, 0x885508, 0x305F9A, 0x884379, 0x146B76, 0x738386,
               0x5E7176, 0xBB3041, 0x14764F, 0x986004, 0x235BB3, 0x8B3F90, 0x066E75, 0xCBD3D2]
            : [0x202B2E, 0xF18D96, 0x88CB9F, 0xE6BC72, 0x90B8F6, 0xD5A1D5, 0x75C9C8, 0xCAD3D5,
               0x85969C, 0xFF9BA0, 0x91E1AB, 0xF0CE80, 0xA8CAFF, 0xE8B1EB, 0x91DDDC, 0xF7F9FA]
        NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            view.nativeBackgroundColor = NSColor(PelorusTheme.canvas).usingColorSpace(.sRGB) ?? .textBackgroundColor
            view.nativeForegroundColor = NSColor(PelorusTheme.ink).usingColorSpace(.sRGB) ?? .textColor
            view.caretColor = NSColor(PelorusTheme.accentText)
            let custom = palette?.colors ?? [:]
            if let bg = custom["background"] { view.nativeBackgroundColor = PluginThemes.color(bg) }
            if let fg = custom["foreground"] { view.nativeForegroundColor = PluginThemes.color(fg) }
            if let cursor = custom["cursor"] { view.caretColor = PluginThemes.color(cursor) }
            let ansi = PluginPalette.ansi.compactMap { custom[$0] }
            view.installColors((ansi.count == 16 ? ansi : colors).map { value in
                SwiftTerm.Color(red8: UInt16(value >> 16), green8: UInt16((value >> 8) & 255), blue8: UInt16(value & 255))
            })
        }
    }

    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 820, height: 480),
                            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular))

    static func display(for session: TerminalSession) -> TerminalSurface {
        if let current = surfaces.object(forKey: session) { return current }
        let surface = TerminalSurface()
        surface.session = session
        surfaces.setObject(surface, forKey: session)
        surface.view.terminalDelegate = surface
        surface.view.enableRectangularAreaChecksum = false
        surface.view.changeScrollback(5_000)
        surface.view.setAccessibilityLabel(session.title)
        let size = surface.view.terminalDimensions
        surface.sizeChanged(source: surface.view, newCols: size.cols, newRows: size.rows)
        session.attachDisplay { data in
            guard !data.isEmpty else { return }
            surface.view.feed(byteArray: Array(data)[...])
        }
        if let above = session.restored?.above, !session.used { surface.returnTo(above) }
        return surface
    }

    /// Starts the line between what was there before the restart and what is new.
    static let divider = "── "

    /// Back to where the person was reading, once the pane has its real size.
    private func returnTo(_ above: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, self.session?.used == false else { return }
            guard let all = self.view.terminalContentSnapshot(region: .all, buffer: .normal),
                  let end = all.rows.last(where: { $0.text.hasPrefix(Self.divider) }) else { return }
            self.view.scrollTo(row: max(0, end.absoluteRow - all.dimensions.rows - above - all.capturedRange.lowerBound))
        }
    }

    func clear() {
        view.clearScrollback()
        view.feed(text: "\u{1b}[2J\u{1b}[H")
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        session?.resize(rows: UInt16(clamping: newRows), cols: UInt16(clamping: newCols))
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) { session?.sendRaw(Data(data)) }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {
        guard source.canScroll, position < 1 else { session?.scrolled(above: nil); return }
        let shown = source.terminalContentSnapshot(region: .viewport)
        session?.scrolled(above: shown.map { $0.liveTopRow - $0.capturedRange.lowerBound })
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return }
        NSWorkspace.shared.open(url)
    }
}

private struct TerminalCanvas: NSViewRepresentable {
    let surface: TerminalSurface
    @Environment(\.colorScheme) var scheme
    func makeNSView(context: Context) -> TerminalView {
        let view = surface.view
        DispatchQueue.main.async { [weak view] in
            if let view, let window = view.window { window.makeFirstResponder(view) }
        }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        surface.updateColors(scheme, palette: PluginThemes.shared.active["terminal"])
    }
}
