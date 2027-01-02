import Foundation
import SwiftUI
import ToolulaCore

/// 一条长期记忆
struct MemoryItem: Codable, Identifiable, Hashable {
    var id = UUID()
    var text: String
    var created = Date()
    var shortId: String { String(id.uuidString.prefix(6)).lowercased() }
}

/// 长期记忆: AI 记住的关于用户的事, 每个新对话都会带上
@MainActor
final class MemoryStore: ObservableObject {
    static let shared = MemoryStore()

    @Published var items: [MemoryItem] = [] { didSet { save() } }
    @Published var enabled = UserDefaults.standard.object(forKey: "memoryEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "memoryEnabled"); publishSharing() }
    }
    @Published var autoSave = UserDefaults.standard.object(forKey: "memoryAutoSave") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoSave, forKey: "memoryAutoSave") }
    }
    /// 代码页的助手和 Bot 能不能看到这些记忆 (会发给它们的服务商); nil = 还没问过用户, 当作不能
    @Published private(set) var forAgents = UserDefaults.standard.object(forKey: "memoryForAgents") as? Bool
    @Published private(set) var askingToShare = false
    private let file = AppPaths.dataFile("memory.json")

    func decideSharing(_ on: Bool) {
        forAgents = on
        askingToShare = false
        UserDefaults.standard.set(on, forKey: "memoryForAgents")
        publishSharing()
    }

    /// 第一次用代码页的助手或 Bot, 而且已经记住了一些事时问一次
    func offerSharing() {
        if forAgents == nil, enabled, !items.isEmpty { askingToShare = true }
    }

    /// 助手由后台程序启动, 读不到这里的设置, 所以写成文件
    private func publishSharing() {
        do { try SharedKnowledge.shareMemory(enabled && forAgents == true) }
        catch { SafeJSON.note("memory-sharing: \(error.localizedDescription)") }
    }

    init() {
        defer { publishSharing() }
        if let list = SafeJSON.load([MemoryItem].self, from: file) { items = list }
    }

    private func save() {
        SafeJSON.save(items, to: file)
    }

    @discardableResult
    func add(_ text: String) -> MemoryItem? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let same = items.first(where: { $0.text == t }) { return same }
        let m = MemoryItem(text: t)
        items.insert(m, at: 0)
        if items.count > 200 { items.removeLast(items.count - 200) }
        return m
    }

    func remove(shortId: String) -> Bool {
        let before = items.count
        items.removeAll { $0.shortId == shortId.lowercased() || $0.id.uuidString == shortId }
        return items.count < before
    }

    /// 写进系统提示的部分
    var promptSection: String {
        guard enabled else { return "" }
        var s = "\n\n【长期记忆】"
        if items.isEmpty {
            s += "（暂无）"
        } else {
            s += "关于用户的信息（[id] 内容），回答时自然地用上，不要逐条复述：\n"
            s += items.prefix(80).map { "- [\($0.shortId)] \($0.text)" }.joined(separator: "\n")
        }
        if autoSave {
            s += "\n用户透露以后有用的信息（身份、所在地、偏好、设备、项目、重要的人和约定）时用 memory_save 记一句，不重复；"
            s += "过时或用户要求忘记时用 memory_save 的 delete_id 删除。不记密码、验证码、证件号、卡号等。"
        }
        return s
    }
}

struct MemoryView: View {
    @ObservedObject var memory = MemoryStore.shared
    @State private var newText = ""
    @State private var editing: UUID?
    @State private var editText = ""
    @State private var confirmClear = false
    @State private var tidying = false
    @State private var tidied: MemoryStore.Tidied?

    var body: some View {
        StudioPage {
            PreferenceGroup("长期记忆", "brain") {
                PreferenceSwitch("使用长期记忆", detail: "新对话会带上下面记住的内容。", isOn: $memory.enabled)
                FineRule()
                PreferenceSwitch("允许 AI 在聊天中自动记住新信息", isOn: $memory.autoSave).disabled(!memory.enabled)
                FineRule()
                PreferenceSwitch("代码页的助手和 Bot 也能使用", detail: "Claude、Codex 等会知道你的偏好，不用重复说明。",
                                 isOn: Binding(get: { memory.forAgents == true }, set: { memory.decideSharing($0) })).disabled(!memory.enabled)
                FineRule()
                Label("记忆只保存在这台电脑上。使用云端模型时，记忆会随对话一起发给服务商。", systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }
            SettingsPanel {
                HStack(spacing: 9) {
                    Image(systemName: "text.badge.checkmark").foregroundStyle(PelorusTheme.accentText).frame(width: 18)
                    Text("记住的内容（\(memory.items.count) 条）").font(TypeScale.section).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if let change = tidied { Button("撤销整理") { memory.undo(change); tidied = nil }.buttonStyle(.studioSoft).controlSize(.small) }
                    if memory.items.count > 1 { Button("整理记忆…") { tidying = true }.buttonStyle(.studioSoft).controlSize(.small) }
                    if !memory.items.isEmpty { Button("全部清空…", role: .destructive) { confirmClear = true }.buttonStyle(.studioSoft).controlSize(.small) }
                }
                HStack(spacing: 8) {
                    TextField("手动添加，例如：我住在德国，常用 Lightroom 修图", text: $newText)
                        .studioField().onSubmit(addNew)
                    Button("添加", action: addNew).buttonStyle(.pelorusPrimary)
                        .disabled(newText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if memory.items.isEmpty {
                    Text("还没有记住任何事。和 AI 聊天时提到你的习惯和偏好，它会自动记下来。")
                        .foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
                }
                ForEach(memory.items) { m in
                    FineRule()
                    HStack(alignment: .top) {
                        if editing == m.id {
                            TextField("", text: $editText, axis: .vertical).studioField()
                                .onSubmit { commitEdit(m) }
                            Button("保存") { commitEdit(m) }
                        } else {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: m.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                Text(m.created, style: .date).font(.caption).foregroundStyle(PelorusTheme.tertiary)
                            }
                            Spacer()
                            Group {
                                Button { editing = m.id; editText = m.text } label: { Image(systemName: "pencil") }
                                    .help(Text("编辑")).accessibilityLabel(Text("编辑"))
                                Button { memory.items.removeAll { $0.id == m.id } } label: { Image(systemName: "trash") }
                                    .help(Text("删除")).accessibilityLabel(Text("删除"))
                            }
                            .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $tidying) {
            MemoryTidySheet(entries: memory.items.map { .init(id: $0.id.uuidString, text: $0.text, date: $0.created) }) { groups in
                guard let change = memory.tidy(groups) else { return String(localized: "记忆刚刚有改动，请重新整理。") }
                tidied = change
                return nil
            }
        }
        .confirmationDialog(Text("清空全部记忆？"), isPresented: $confirmClear) {
            Button("全部清空", role: .destructive) { memory.items.removeAll(); tidied = nil }
            Button("取消", role: .cancel) {}
        } message: { Text("删除后无法恢复。") }
    }

    func addNew() {
        memory.add(newText)
        newText = ""
    }

    func commitEdit(_ m: MemoryItem) {
        if let i = memory.items.firstIndex(where: { $0.id == m.id }) {
            let t = editText.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { memory.items.remove(at: i) } else { memory.items[i].text = t }
        }
        editing = nil
    }
}
