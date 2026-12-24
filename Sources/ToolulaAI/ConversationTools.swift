import SwiftUI
import ToolulaCore

// 对话里的辅助控件: 水位、先做计划、回到某条消息、命令列表

/// A quiet button of the message field. Blue only while it is on.
struct ComposerLabel: View {
    let title: LocalizedStringKey
    /// Nil for a slash, which is what the user would type.
    let icon: String?
    var words = true
    var on = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon) } else { Text(verbatim: "/").font(.body.weight(.semibold)).frame(minWidth: 10) }
            if words { Text(title) }
        }
        .fixedSize().padding(.horizontal, 8).padding(.vertical, 5)
        .foregroundStyle(on ? PelorusTheme.accentText : PelorusTheme.subtle)
        .background(on ? PelorusTheme.navSelected : PelorusTheme.ink.opacity(hovering ? 0.06 : 0), in: Capsule())
        .contentShape(Capsule()).onHover { hovering = $0 }
    }
}

struct PlanStrip: View {
    @ObservedObject var model: AgentController

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "list.bullet.clipboard")
            Text("先做计划：Claude 只看不改，等你同意").fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("关闭") { model.setPlanning(false) }.buttonStyle(.plain).disabled(model.session.busy)
        }
        .font(.caption).foregroundStyle(PelorusTheme.accentText)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 9))
    }
}

// MARK: Water level

/// Fills from the bottom, with a wave as its surface.
struct Water: Shape {
    let level: Double
    let wave: CGFloat
    let height: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let top = rect.maxY - rect.height * level
        path.move(to: CGPoint(x: rect.minX, y: top))
        var x = rect.minX, up = true
        while x < rect.maxX {
            path.addQuadCurve(to: CGPoint(x: x + wave, y: top), control: CGPoint(x: x + wave / 2, y: top + (up ? -height : height)))
            x += wave
            up.toggle()
        }
        path.addLine(to: CGPoint(x: x, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

enum WaterLevel {
    static func color(_ level: Double) -> Color { level < 0.8 ? PelorusTheme.accent : PelorusTheme.amber }
    static func percent(_ level: Double) -> String { "\(max(1, Int((level * 100).rounded())))%" }
    static func words(_ level: Double) -> LocalizedStringKey {
        level < 0.6 ? "还很宽裕" : level < 0.8 ? "还够用" : "快满了，建议压缩"
    }
}

/// How full the conversation is. Click for more.
struct ContextGauge: View {
    @ObservedObject var model: AgentController
    let directory: String
    let context: AgentContext
    let level: Double
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            Text(verbatim: WaterLevel.percent(level)).font(.system(size: 11).monospacedDigit())
                .foregroundStyle(level < 0.8 ? PelorusTheme.ink : PelorusTheme.amber)
                .frame(width: 46, height: 24)
                .background { Water(level: level, wave: 12, height: 3).fill(WaterLevel.color(level).opacity(0.28)) }
                .clipShape(Capsule()).overlay(Capsule().stroke(PelorusTheme.border)).contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(Text("对话已用空间")).accessibilityLabel(Text("对话已用空间")).accessibilityValue(Text(verbatim: WaterLevel.percent(level)))
        .popover(isPresented: $open, arrowEdge: .top) {
            ContextPanel(model: model, directory: directory, context: context) { open = false }
        }
    }
}

struct ContextPanel: View {
    @ObservedObject var model: AgentController
    let directory: String
    let context: AgentContext
    var close: () -> Void = {}
    @State private var share: ClaudeControl.Share?

    private var claude: Bool { model.session.provider == .claude }

    var body: some View {
        let context = share?.context ?? context, level = context.level ?? 0
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已用 \(AgentContext.short(context.used))，共 \(AgentContext.short(context.limit ?? 0))")
                Spacer()
                Text(verbatim: WaterLevel.percent(level)).monospacedDigit()
            }.foregroundStyle(PelorusTheme.subtle)
            Text(WaterLevel.words(level)).font(.body.weight(.semibold))
                .padding(.horizontal, 12).padding(.top, 8).frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
                .background { Water(level: level, wave: 24, height: 5).fill(WaterLevel.color(level).opacity(0.3)) }
                .background(PelorusTheme.surfaceMuted)
                .clipShape(RoundedRectangle(cornerRadius: 9)).overlay(RoundedRectangle(cornerRadius: 9).stroke(PelorusTheme.border))
            if let share {
                line("对话内容", share.conversation)
                line("工具和说明", share.overhead)
            }
            if claude {
                Text("压缩会把前面的对话缩成摘要，腾出空间。满了会自动压缩。").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                let button = Button { model.send("/compact"); close() } label: { Text("压缩对话").frame(maxWidth: .infinity) }
                    .disabled(model.session.busy || model.terminal != nil || !model.installed)
                if level < 0.8 { button.buttonStyle(.studioSoft) } else { button.buttonStyle(.pelorusPrimary) }
            }
        }
        .font(.callout).foregroundStyle(PelorusTheme.ink).padding(16).frame(width: 280)
        .task {
            // A running turn would have changed it by the time the answer is there.
            guard claude, !model.session.busy else { return }
            let session = model.session, directory = directory
            share = await Task.detached { try? ClaudeControl.share(session, directory: directory) }.value
        }
    }

    private func line(_ title: LocalizedStringKey, _ tokens: Int) -> some View {
        HStack { Text(title); Spacer(); Text(verbatim: AgentContext.short(tokens)).monospacedDigit() }.foregroundStyle(PelorusTheme.subtle)
    }
}

struct CompactionMark: View {
    let before: Int
    let after: Int

    var body: some View {
        HStack(spacing: 10) {
            PelorusTheme.border.frame(height: 1)
            Label("已压缩前面的对话 · \(AgentContext.short(before)) → \(AgentContext.short(after))", systemImage: "drop")
                .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize()
            PelorusTheme.border.frame(height: 1)
        }
    }
}

// MARK: Going back

struct CodingMessageActions: View {
    let text: String
    let goBack: (() -> Void)?
    let branch: (() -> Void)?

    var body: some View {
        HStack(spacing: 14) {
            Button("复制") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            if let goBack {
                Button("回到这里", action: goBack).foregroundStyle(PelorusTheme.accentText)
                    .help(Text("把这条消息放回输入框，改了再发。可以同时恢复之后改过的文件。"))
            }
            if let branch {
                Button("从这里另开对话", action: branch).help(Text("在新标签里从这条消息之前继续。文件和这个对话都不变。"))
            }
        }
        .buttonStyle(.plain).font(.caption).foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 4)
    }
}

struct ReturnSheet: View {
    @ObservedObject var model: AgentController
    let entry: AgentEntry
    let done: (AgentSession) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var plan: AgentRuntime.Rewind?
    @State private var looked = false
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("回到这条消息之前？").font(TypeScale.section)
                Spacer()
                SheetCloseButton()
            }
            Text("这条消息会放回输入框，你可以改了再发。现在的对话会保留在历史里。")
                .foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            if let plan, !plan.files.isEmpty { files(plan) }
            else if looked { Text("这条消息之后没有可以恢复的文件改动。").font(.callout).foregroundStyle(PelorusTheme.subtle) }
            else { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在查看改过的文件…").foregroundStyle(PelorusTheme.subtle) } }
            if let failure { Text(verbatim: failure).foregroundStyle(PelorusTheme.amber).fixedSize(horizontal: false, vertical: true) }
            VStack(spacing: 8) {
                if let plan, !plan.files.isEmpty {
                    Button { go(plan) } label: { Text("同时恢复这 \(plan.files.count) 个文件").frame(maxWidth: .infinity) }.buttonStyle(.pelorusPrimary)
                    Button { go(nil) } label: { Text("只回到对话，文件不动").frame(maxWidth: .infinity) }.buttonStyle(.studioSoft)
                } else {
                    Button { go(nil) } label: { Text("回到这里").frame(maxWidth: .infinity) }.buttonStyle(.pelorusPrimary).disabled(!looked)
                }
            }
            .controlSize(.large).disabled(working)
        }
        .foregroundStyle(PelorusTheme.ink).padding(20).frame(width: 400).background(PelorusTheme.canvas)
        .task {
            plan = try? await model.rewindPreview(entry)
            looked = true
        }
    }

    private func files(_ plan: AgentRuntime.Rewind) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Claude 之后改过的文件")
                Spacer()
                Text(verbatim: "+\(plan.insertions) −\(plan.deletions)").monospacedDigit().foregroundStyle(PelorusTheme.subtle)
            }.font(.callout.weight(.medium))
            AdaptiveScroll {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.files, id: \.self) { file in
                        Text(verbatim: AgentPath.short(file, root: model.root)).lineLimit(1).truncationMode(.middle).help(Text(verbatim: file))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 150).fixedSize(horizontal: false, vertical: true)
            Text("现在的版本会先放进废纸篓。命令改动的文件不会恢复。").font(.caption).foregroundStyle(PelorusTheme.subtle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout).padding(12).pelorusCard()
    }

    private func go(_ plan: AgentRuntime.Rewind?) {
        working = true
        failure = nil
        Task {
            if let branch = await model.branch(before: entry, restoring: plan) {
                dismiss()
                done(branch)
            } else {
                failure = model.warning
                model.warning = nil
                working = false
            }
        }
    }
}

struct RestoredFiles: View {
    let files: [String]

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 3) { ForEach(files, id: \.self) { Text(verbatim: $0).textSelection(.enabled) } }
                .font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
        } label: {
            Label("已恢复 \(files.count) 个文件，之前的版本在废纸篓里", systemImage: "arrow.uturn.backward").font(.callout)
        }
        .foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 8)
    }
}

enum AgentPath {
    /// Inside the workspace without its folder, elsewhere with `~`.
    static func short(_ path: String, root: String) -> String {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path, base = URL(fileURLWithPath: root).resolvingSymlinksInPath().path + "/"
        return file.hasPrefix(base) ? String(file.dropFirst(base.count)) : (file as NSString).abbreviatingWithTildeInPath
    }
}

// MARK: Commands

/// What `/` offers, kept for a few minutes per folder.
@MainActor
final class ClaudeCommands {
    static let shared = ClaudeCommands()
    private var lists: [String: (asked: Date, task: Task<[ClaudeControl.Command]?, Never>)] = [:]

    /// The ones most people need, in plain words. Shown at once and first.
    static var known: [ClaudeControl.Command] {
        [("compact", String(localized: "把前面的对话缩短，腾出空间")),
         ("code-review", String(localized: "检查这次改动有没有问题")),
         ("simplify", String(localized: "把刚写的代码整理得更简单")),
         ("init", String(localized: "为这个项目写一份说明给 Claude 看")),
         ("security-review", String(localized: "检查这次改动的安全问题")),
         ("context", String(localized: "看看是什么占用了对话空间")),
         ("usage", String(localized: "查看 Claude 的用量"))].map { ClaudeControl.Command(name: $0.0, detail: $0.1) }
    }

    func list(in directory: String) async -> [ClaudeControl.Command] {
        if lists[directory].map({ Date().timeIntervalSince($0.asked) > 300 }) ?? true {
            lists[directory] = (Date(), Task.detached(priority: .userInitiated) { try? ClaudeControl.commands(in: directory) })
        }
        guard let found = await lists[directory]?.task.value else {
            lists[directory] = nil
            return Self.known
        }
        return Self.merge(found)
    }

    static func merge(_ found: [ClaudeControl.Command]) -> [ClaudeControl.Command] {
        let names = Set(found.map(\.name)), first = known.filter { names.contains($0.name) }, own = Set(first.map(\.name))
        return first + found.filter { !own.contains($0.name) }
    }
}
