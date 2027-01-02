import SwiftUI
import ToolulaCore

/// Keep independent drafts so inspecting a journal entry never discards an edit.
@MainActor
final class BotMemoryEditor: ObservableObject {
    typealias File = BotMemory.Document
    let memory: BotMemory
    @Published private var originals: [File: WorktreeEdit] = [:]
    @Published private var drafts: [File: String] = [:]
    @Published private(set) var issues: [File: String] = [:]

    init(memory: BotMemory) { self.memory = memory }
    func loaded(_ file: File) -> Bool { originals[file] != nil }
    func text(_ file: File) -> String { drafts[file] ?? "" }
    func edit(_ file: File, _ value: String) { drafts[file] = value }
    func changed(_ file: File) -> Bool { loaded(file) && !text(file).utf8.elementsEqual((originals[file]?.text ?? "").utf8) }
    var dirty: Bool { File.allCases.contains(where: changed) }

    func reload(_ file: File) {
        do {
            let item = try memory.read(file)
            originals[file] = item
            drafts[file] = item.text
            issues[file] = nil
        } catch { issues[file] = error.localizedDescription }
    }

    func save(_ file: File) {
        guard let old = originals[file], changed(file) else { return }
        do {
            let result = try memory.save(file, text: text(file), replacing: old)
            originals[file] = result
            drafts[file] = result.text
            issues[file] = nil
        } catch { issues[file] = error.localizedDescription }
    }

    func remember(_ entry: String) {
        guard loaded(.memory) else { return }
        let current = text(.memory)
        edit(.memory, current + (current.isEmpty || current.hasSuffix("\n") ? "" : "\n") + "- " + entry + "\n")
    }
}

struct BotMemorySheet: View {
    private typealias File = BotMemory.Document
    let bot: BotRecord
    let onClose: () -> Void
    @StateObject private var editor: BotMemoryEditor
    @ObservedObject private var bots = BotOrchestrator.shared
    @State private var selected: File? = .memory
    @State private var discard = false
    @State private var reload = false
    @State private var tidying = false

    init(bot: BotRecord, onClose: @escaping () -> Void) {
        self.bot = bot
        self.onClose = onClose
        _editor = StateObject(wrappedValue: BotMemoryEditor(memory: BotOrchestrator.shared.memory(for: bot)))
    }

    private var entries: [String] {
        let current = bots.bots.first { $0.id == bot.id && $0.projectId == bot.projectId && $0.worktreeId == bot.worktreeId }
        return (current ?? bot).memoryJournal.split(separator: "\n").reversed().map(String.init)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "brain.head.profile").font(.title2).foregroundStyle(PelorusTheme.accentText)
                Text(verbatim: bot.name).font(.title2.weight(.semibold)).lineLimit(1)
                Spacer()
                Button {
                    NSWorkspace.shared.open(editor.memory.directory)
                } label: { Label("打开记忆目录", systemImage: "folder") }
                Button("关闭") { if editor.dirty { discard = true } else { onClose() } }
                    .keyboardShortcut(.cancelAction)
            }
            Picker("记忆文件", selection: $selected) {
                ForEach(File.allCases, id: \.self) { file in
                    Text(verbatim: file.rawValue + (editor.changed(file) ? " •" : "")).tag(Optional(file))
                }
                Text("运行日志").tag(File?.none)
            }.pickerStyle(.segmented).labelsHidden()

            if let file = selected { document(file) }
            else { journal }

            Text("两份文件会随下次新任务发送给所选模型。请勿写入密钥或密码。")
                .font(.caption).foregroundStyle(PelorusTheme.subtle)
            if bot.projectId == nil {
                Text("此 Bot 未绑定项目，在不同项目中运行时会共用这份记忆。")
                    .font(.caption).foregroundStyle(PelorusTheme.amber)
            }
        }
        .padding(24).frame(width: 620, height: 500)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .interactiveDismissDisabled(editor.dirty)
        .onAppear {
            for file in File.allCases where !editor.loaded(file) { editor.reload(file) }
        }
        .sheet(isPresented: $tidying) {
            // Only the draft changes. Saving stays a step of its own.
            MemoryTidySheet(entries: MemoryTidy.points(editor.text(.memory))) { groups in
                guard let text = MemoryTidy.apply(groups, to: editor.text(.memory)) else { return String(localized: "记忆刚刚有改动，请重新整理。") }
                editor.edit(.memory, text)
                return nil
            }
        }
        .alert("丢弃所有未保存的记忆草稿？", isPresented: $discard) {
            Button("取消", role: .cancel) {}
            Button("丢弃", role: .destructive, action: onClose)
        }
        .alert("重新载入并丢弃未保存的改动？", isPresented: $reload) {
            Button("取消", role: .cancel) {}
            Button("重新载入", role: .destructive) { if let selected { editor.reload(selected) } }
        }
    }

    @ViewBuilder private func document(_ file: File) -> some View {
        if file == .soul {
            Text("补充 Bot 的职责、工作方式和边界。原有职责说明仍会保留。").font(.callout)
        } else {
            Text("记录长期有效的项目约定、关键决定和注意事项。也可以从运行日志摘录。").font(.callout)
        }
        if let message = editor.issues[file] {
            Text(verbatim: message).font(.callout).foregroundStyle(PelorusTheme.removedLine)
        }
        TextEditor(text: Binding(get: { editor.text(file) }, set: { editor.edit(file, $0) }))
            .id(file).font(.body.monospaced()).scrollContentBackground(.hidden)
            .disabled(!editor.loaded(file)).padding(12)
            .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
            .accessibilityLabel(Text(verbatim: file.rawValue))
        HStack {
            let bytes = editor.text(file).utf8.count
            Text(verbatim: "\(bytes) / \(BotMemory.limit) B").monospacedDigit()
                .foregroundStyle(bytes > BotMemory.limit ? PelorusTheme.removedLine : PelorusTheme.subtle)
            if editor.changed(file) { Text("未保存").foregroundStyle(PelorusTheme.amber) }
            Spacer()
            if file == .memory { Button("整理记忆…") { tidying = true }.disabled(MemoryTidy.points(editor.text(file)).count < 2) }
            Button("重新载入") {
                if editor.changed(file) { reload = true } else { editor.reload(file) }
            }
            Button("保存") { editor.save(file) }
                .buttonStyle(.pelorusPrimary).keyboardShortcut("s")
                .disabled(!editor.changed(file) || bytes > BotMemory.limit)
        }
    }

    private var journal: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自动保留最近 12 条摘要。加入草稿后请先核对，再保存到 MEMORY.md。").font(.callout)
            if entries.isEmpty {
                ContentUnavailableView("暂无运行日志", systemImage: "clock")
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                            HStack(alignment: .top, spacing: 12) {
                                Text(verbatim: entry).textSelection(.enabled).font(.callout)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button("加入记忆草稿") {
                                    editor.remember(entry)
                                    selected = .memory
                                }.controlSize(.small).disabled(!editor.loaded(.memory))
                            }.padding(12).background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
