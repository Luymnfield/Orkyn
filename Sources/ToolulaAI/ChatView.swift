import SwiftUI
import UniformTypeIdentifiers

struct ChatHistoryList: View {
    @EnvironmentObject var chat: ChatStore
    @State private var confirmDeleteAll = false
    var shown: [Conversation] { chat.conversations.filter { !$0.messages.isEmpty || chat.running.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("最近的对话").font(.caption.weight(.medium)).foregroundStyle(PelorusTheme.subtle)
                Spacer()
            }.padding(.horizontal, 16).padding(.bottom, 6)
            List(selection: $chat.selected) {
                ForEach(shown) { c in
                    ConversationRow(conversation: c, running: chat.running.contains(c.id)) { chat.delete(c.id) }
                    .tag(c.id)
                    .contextMenu {
                        Button("导出为 Markdown…") { ChatExport.save(c, pdf: false) }
                        Button("导出为 PDF…") { ChatExport.save(c, pdf: true) }
                        Divider()
                        Button("删除对话", role: .destructive) { chat.delete(c.id) }
                        Divider()
                        Button("删除所有空对话") { chat.deleteEmpty() }
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if shown.isEmpty {
                    Text("还没有对话").font(.callout).foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 16).padding(.top, 6)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .onDeleteCommand { if let id = chat.selected { chat.delete(id) } }

            if !shown.isEmpty {
                HStack {
                    Text(verbatim: String(shown.count)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Menu {
                        Button("删除所有空对话") { chat.deleteEmpty() }
                        Button("删除全部对话…", role: .destructive) { confirmDeleteAll = true }
                    } label: { Image(systemName: "trash").accessibilityLabel(Text("删除对话")) }
                    .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(Text("删除对话"))
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .confirmationDialog(Text("删除全部 \(chat.conversations.count) 个对话？"), isPresented: $confirmDeleteAll) {
            Button("删除全部", role: .destructive) { chat.deleteAll() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后无法恢复。")
        }
    }
}

struct ChatView: View {
    @EnvironmentObject var chat: ChatStore

    var body: some View {
        Group {
            if let c = chat.current {
                ConversationView(conversationId: c.id, inWorkbench: false).id(c.id)
            } else {
                Color.clear.task {
                    if chat.current == nil {
                        if let first = chat.conversations.first(where: { !$0.messages.isEmpty }) {
                            chat.selected = first.id
                        } else { chat.newConversation() }
                    }
                }
            }
        }
    }
}

/// 对话列表的一行: 鼠标移上去时右边出现删除按钮
struct ConversationRow: View {
    let conversation: Conversation
    let running: Bool
    let onDelete: () -> Void
    @State private var hover = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                (conversation.title.isEmpty || conversation.title == "新对话" ? Text("新对话") : Text(conversation.title)).lineLimit(1)
                Text(conversation.updated, style: .relative).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if running {
                ProgressView().controlSize(.mini)
            } else if hover {
                Button(action: onDelete) {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(Text("删除对话"))
            }
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

struct ConversationView: View {
    @EnvironmentObject var chat: ChatStore
    @ObservedObject var models = ModelManager.shared
    @ObservedObject var workbench = WorkbenchState.shared
    let conversationId: UUID
    var inWorkbench: Bool = false
    var branchName: String? = nil
    @State private var input = UnsentText.load(UnsentText.chat)
    @StateObject private var keys = ComposerKeys()
    @StateObject private var skillPicker = SkillPicker()
    @FocusState private var typing: Bool
    @State private var images: [String] = []
    @State private var docs: [DocAttachment] = []
    @State private var reading: [String] = []       // 正在取文字的文件名
    @State private var docError: String?
    @State private var picking = false

    var conv: Conversation? { chat.conversations.first { $0.id == conversationId } }
    var isRunning: Bool { chat.running.contains(conversationId) }

    var body: some View {
        let isEmptyChat = conv?.messages.filter({ $0.hidden != true }).isEmpty ?? true
        VStack(spacing: 0) {
            if isEmptyChat {
                heroEmptyView
            } else {
                messagesView
                composer
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .background(PelorusTheme.canvas)
        .onDrop(of: [.fileURL], isTargeted: nil) { p in
            loadURLs(p) { urls in addFiles(urls) }
            return true
        }
        .task(id: conv?.model) { if let m = conv?.model { await chat.refreshContextLimit(m) } }
        .task(id: "\(conversationId)|\(conv?.model ?? "")|\(conv?.agent ?? false)") {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { chat.warmUp(conversationId) }
        }
    }

    private var heroEmptyView: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 10) {
                    OrkynWake().frame(height: 60)
                    GreetingLine().id(conversationId)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, 6)

                if inWorkbench && !workbench.changedFiles.isEmpty {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption)
                            .foregroundStyle(PelorusTheme.accentText)
                        Text("\(workbench.changedFiles.count) 个文件存在未提交变更 · 引擎就绪")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("查看更改") {
                            workbench.openInspector(.changes)
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 6))
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
                }

                composerBox
                composerFooterControls

                heroWorkQueue
                    .padding(.top, 12)
            }
            .frame(maxWidth: 660)
            .padding(.horizontal, 32)

            Spacer(minLength: 48)
        }
    }

    @ViewBuilder
    private var heroWorkQueue: some View {
        VStack(alignment: .leading, spacing: 6) {
            let activeWorkers = inWorkbench ? workbench.worktrees.filter { $0.status == .working || $0.status == .inReview } : []
            ForEach(activeWorkers.prefix(2)) { wt in
                Button {
                    workbench.selectedWorktreeId = wt.id
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("进行中")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(PelorusTheme.amber)
                        Text(verbatim: wt.displayName ?? wt.name)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if inWorkbench && !workbench.changedFiles.isEmpty {
                Button {
                    workbench.openInspector(.changes)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("继续未提交的工作")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if activeWorkers.isEmpty && (!inWorkbench || workbench.changedFiles.isEmpty) {
                let quickPrompts = [
                    String(localized: "审查当前项目未提交的修改并给出改进建议"),
                    String(localized: "看看下载文件夹里有什么，帮我按类型整理一下"),
                    String(localized: "把桌面上的照片用日系清新风格修好并导出")
                ]
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: Space.s)], spacing: Space.s) {
                    ForEach(Array(zip(["checklist", "folder", "camera.filters"], quickPrompts)), id: \.1) { icon, prompt in
                        SuggestionCard(icon: icon, text: prompt) { input = prompt }
                    }
                }
                .padding(.top, Space.xs)
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: 消息

    var messagesView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let conv {
                        if conv.messages.isEmpty { suggestions }
                        let results = ToolResult.all(conv, running: isRunning, asking: chat.asking(conversationId))
                        let skillable = Self.skillWorthy(conv)
                        let turnEnds = ChatStore.turnEnds(conv)
                        ForEach(conv.messages.filter { $0.hidden != true }) { m in
                            LiveMessage(live: chat.live, message: m,
                                        toolResult: results[m.id] ?? [:],
                                        onRetry: { chat.retryLast() },
                                        actions: MessageActions(
                                            busy: isRunning,
                                            isLast: m.id == conv.messages.last(where: { $0.role != "tool" })?.id,
                                            edit: { t in chat.editAndResend(conversationId, message: m.id, text: t) },
                                            branch: { chat.branch(conversationId, upTo: m.id) },
                                            retry: { chat.retryLast() },
                                            retryWith: { chat.retry(with: $0) },
                                            undoTurn: turnEnds[m.id],
                                            saveSkill: skillable == m.id ? { chat.send(String(localized: "把刚才完成这个任务的做法总结成一个以后可以反复使用的技能并保存（用 use_skill，同时给 name、description 和 instructions；步骤写得通用一些，具体的文件名、数字换成「用户指定的…」这类说法）。")) } : nil))
                                .id(m.id)
                            if m.id == conv.summaryUntil, let s = conv.summary { CompressedDivider(conversationId: conversationId, summary: s, tokens: conv.compressedTokens) }
                        }
                        if chat.compressing.contains(conversationId) {
                            HStack { ProgressView().controlSize(.small); Text("正在压缩较早的对话…").foregroundStyle(.secondary) }
                        }
                        if let a = chat.approval(for: conversationId) { ApprovalCard(approval: a) }
                        if !isRunning, let why = ChatStore.interrupted(conv) {
                            HStack(spacing: 8) {
                                Image(systemName: "pause.circle").foregroundStyle(PelorusTheme.amber)
                                Text(why).font(.callout).foregroundStyle(.secondary)
                                Button("继续") { chat.resume(conversationId) }.buttonStyle(.pelorusPrimary)
                            }
                            .padding(8)
                            .background(PelorusTheme.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        }
                        if isRunning { ThinkingIndicator(live: chat.live, last: conv.messages.last, conversationId: conversationId) }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                        .background(LiveScroller(live: chat.live, proxy: proxy))
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .frame(maxWidth: 740)
                .frame(minWidth: 0, maxWidth: .infinity)
            }
            .onChange(of: conv?.messages.last?.text) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: conv?.messages.count) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: chat.approval(for: conversationId)?.id) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
        }
    }

    /// 刚做完的这一轮用了 5 次以上工具、顺利完成、还没存过技能: 返回最后那条回答的 id (在它下面建议「存成技能」)
    static func skillWorthy(_ conv: Conversation) -> UUID? {
        guard let last = conv.messages.last, last.role == "assistant", !last.text.isEmpty, last.stuck != true, last.error == nil else { return nil }
        let start = conv.messages.lastIndex { $0.role == "user" && $0.hidden != true } ?? 0
        let calls = conv.messages[start...].flatMap(\.toolCalls)
        guard calls.filter({ $0.name != "plan" }).count >= 5, !calls.contains(where: { Tools.normalize($0).name == "create_skill" }) else { return nil }
        return last.id
    }

    /// 所有工具结果 (调用 id -> 结果), 每次刷新只算一遍
    var suggestions: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                PelorusMark(size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Orkyn")
                        .font(PelorusTheme.editorialFont(size: 24, weight: .semibold))
                    Text("试试这些：")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 12)

            let items = [String(localized: "我的 Mac 还剩多少硬盘空间？哪些文件夹最占地方？"),
                         String(localized: "看看下载文件夹里有什么，帮我按类型整理一下"),
                         String(localized: "把桌面上的照片用日系清新风格修好并导出"),
                         String(localized: "写一个 Python 脚本，把一个文件夹里的图片批量缩小到 2000 像素"),
                         String(localized: "解释一下 MLX 和 GGUF 有什么区别")]
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(items, id: \.self) { s in
                    Button { input = s } label: {
                        Text(s)
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .pelorusCard(elevated: true, cornerRadius: 10)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: 输入框

    /// 图片当图片发; 其他文件 (PDF / Word / Excel / PPT / 文本 / 代码) 先取出文字
    func addFiles(_ urls: [URL]) {
        docError = nil
        for u in urls {
            if DocReader.isImage(u) {
                if let a = chat.attach(u) { images.append(a) }
                continue
            }
            let name = u.lastPathComponent
            reading.append(name)
            Task {
                let r = await Task.detached(priority: .userInitiated) { Result { try DocReader.load(u) } }.value
                reading.removeAll { $0 == name }
                switch r {
                case .success(let d): docs.append(d)
                case .failure(let e): docError = "\(name)：\(e.localizedDescription)"
                }
            }
        }
    }

    var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            composerBox
            composerFooterControls
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .frame(maxWidth: 740)
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    private var composerBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !docs.isEmpty || !reading.isEmpty || docError != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(docs) { d in
                            DocChip(doc: d) { docs.removeAll { $0.id == d.id } }
                        }
                        ForEach(reading, id: \.self) { n in
                            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text(n).lineLimit(1) }
                                .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                        }
                        if let docError {
                            Text(docError).font(.caption).foregroundStyle(PelorusTheme.danger).lineLimit(2)
                        }
                    }
                }
            }
            if !images.isEmpty {
                HStack {
                    ForEach(images, id: \.self) { p in
                        ZStack(alignment: .topTrailing) {
                            if let img = NSImage(contentsOfFile: p) {
                                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill).frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            Button { images.removeAll { $0 == p } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).padding(2)
                                .accessibilityLabel(Text("移除图片"))
                        }
                    }
                    if let conv, !(models.model(conv.model)?.vision ?? false) {
                        Text("当前模型看不了图片，请切换到带 👁 的模型").font(.caption).foregroundStyle(PelorusTheme.amber)
                    }
                }
            }
            DictationPreview()

            if inWorkbench && !workbench.changedFiles.isEmpty && !(conv?.messages.filter({ $0.hidden != true }).isEmpty ?? true) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.caption2)
                                .foregroundStyle(PelorusTheme.accentText)
                            Text("\(workbench.changedFiles.count) 个文件已修改")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(workbench.changedFiles.prefix(5), id: \.path) { file in
                            Button {
                                let staged = workbench.gitSnapshot?.changes.first(where: { $0.path == file.path }).map { $0.staged && !$0.unstaged } ?? false
                                workbench.openDiffTab(path: file.path, staged: staged)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: file.status)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(file.status.contains("?") ? PelorusTheme.live : PelorusTheme.accentText)
                                    Text(verbatim: (file.path as NSString).lastPathComponent)
                                        .font(.caption2.monospaced())
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(PelorusTheme.surface, in: Capsule())
                                .overlay(Capsule().stroke(PelorusTheme.border))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                if input.hasPrefix("@"), images.isEmpty, docs.isEmpty, reading.isEmpty {
                    TeamMention(draft: $input)
                }
                ZStack(alignment: .topLeading) {
                    if input.isEmpty {
                        Text("描述任务，/ 使用技能，@ 指派成员")
                            .font(.body)
                            .foregroundStyle(PelorusTheme.subtle)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 6)
                    }
                    TextEditor(text: $input)
                        .onChange(of: input) { _, text in UnsentText.save(text, UnsentText.chat); skillPicker.follow(text, focused: typing) }
                        .onChange(of: typing) { _, now in skillPicker.follow(input, focused: now) }
                        .onChange(of: input.isEmpty) { _, empty in if !empty { prepareCLI() } }
                        .font(.system(size: 14))
                        .scrollContentBackground(.hidden)
                        .focused($typing)
                        .background { ComposerKeyView(keys: keys) }
                        .onAppear { keys.press = press; skillPicker.keys = keys }
                        .frame(minHeight: 50, maxHeight: 140)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button {
                        let p = NSOpenPanel(); p.allowsMultipleSelection = true; p.canChooseDirectories = false
                        if p.runModal() == .OK { addFiles(p.urls) }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("添加图片或文档：PDF、Word、Excel、PPT、文本、代码（也可以直接拖进来）")
                    .accessibilityLabel(Text("添加图片或文档"))

                    if let conv {
                        Button {
                            chat.update(conversationId) { $0.autoApprove.toggle() }
                            chat.save()
                        } label: {
                            ComposerToggle(icon: conv.autoApprove ? "checkmark.shield.fill" : "shield", title: "自动允许", on: conv.autoApprove && conv.office != true)
                        }
                        .buttonStyle(.plain).disabled(conv.office == true)
                        .help(conv.office == true ? Text("这个对话能读取邮件，所以每次操作都会先问你") : conv.autoApprove ? Text("已开启自动允许命令") : Text("执行命令前询问确认"))
                        .accessibilityLabel(Text("安全确认"))

                        Button {
                            chat.update(conversationId) { $0.agent.toggle() }
                            chat.save()
                        } label: {
                            ComposerToggle(icon: conv.agent ? "hammer.fill" : "hammer", title: "可操作", on: conv.agent)
                        }
                        .buttonStyle(.plain)
                        .help("打开后 AI 可以执行命令、读写文件、修图（每条命令会先问你）")
                        .accessibilityLabel(Text("可执行操作"))
                    }

                    Spacer()

                    DictationButton { t in input += (input.isEmpty || input.hasSuffix(" ") ? "" : " ") + t }

                    if isRunning {
                        Button { chat.stop(conversationId) } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(PelorusTheme.sendForeground)
                                .frame(width: 26, height: 26)
                                .background(PelorusTheme.sendFill, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("停止")
                        .accessibilityLabel(Text("停止"))
                    } else {
                        let empty = (input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty && docs.isEmpty) || !reading.isEmpty
                        Button { sendNow() } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(empty ? Color.secondary.opacity(0.6) : PelorusTheme.sendForeground)
                                .frame(width: 26, height: 26)
                                .background(empty ? PelorusTheme.surfaceMuted : PelorusTheme.sendFill, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("发送"))
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(empty)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .orkComposer()
            .overlay(alignment: .top) { SkillChoices(picker: skillPicker, floating: true).alignmentGuide(.top) { $0[.bottom] + 8 } }
        }
    }

    private func setFolder(_ path: String) {
        chat.update(conversationId) { $0.workDir = path }
        chat.save()
        prepareCLI()
    }

    @ViewBuilder
    private var composerFooterControls: some View {
        if let conv {
            let currentModelName = CLIChatModel.name(conv.model) ?? models.model(conv.model)?.displayName ?? (conv.model.split(separator: "/").last.map(String.init) ?? conv.model)
            let reasonTitle: String = switch conv.reasoning {
            case "low": String(localized: "低")
            case "medium": String(localized: "中")
            case "high": String(localized: "高")
            default: String(localized: "快")
            }

            let branch = conv.workDir == workbench.selectedWorktree?.path ? branchName : nil
            ViewThatFits(in: .horizontal) {
                footerRow(conv, name: currentModelName, reasonTitle: reasonTitle, branch: branch, compact: false)
                    .fixedSize(horizontal: false, vertical: true)
                footerRow(conv, name: currentModelName, reasonTitle: reasonTitle, branch: branch, compact: true)
            }
        }
    }

    private func footerRow(_ conv: Conversation, name currentModelName: String, reasonTitle: String, branch: String?, compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 12) {
            Menu {
                Button("个人") { setFolder(NSHomeDirectory()) }
                ForEach(workbench.worktrees) { tree in
                    Button(tree.displayName ?? tree.name) { setFolder(tree.path) }
                }
                Divider()
                Button("选择文件夹…") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true
                    p.canChooseFiles = false
                    p.directoryURL = URL(fileURLWithPath: conv.workDir)
                    if p.runModal() == .OK, let url = p.url { setFolder(url.path) }
                }
            } label: {
                let folder = conv.workDir == NSHomeDirectory() ? String(localized: "个人") : (conv.workDir as NSString).lastPathComponent
                let shownBranch = branch.flatMap { !compact && !$0.isEmpty && $0 != folder ? $0 : nil }
                ComposerChip(icon: "folder", text: folder, detail: shownBranch, maxWidth: compact ? 66 : 150)
                    .accessibilityLabel(Text("工作目录：\([folder, shownBranch].compactMap { $0 }.joined(separator: " · "))"))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help(Text("工作目录：\(conv.workDir)"))

            Spacer(minLength: 4)

            if !compact && !conv.messages.isEmpty {
                ContextBar(conv: conv, running: isRunning, compact: true)
            }

            Button { picking.toggle() } label: {
                let shown = CLIChatModel.label(conv.model, effort: conv.effort) ?? currentModelName + " · " + reasonTitle
                ComposerChip(icon: CLIChatModel.parse(conv.model).map { CLIChatModel.icon($0.provider) } ?? "cpu",
                             text: shown, maxWidth: compact ? 110 : 220)
            }
            .buttonStyle(.plain).fixedSize()
            .help(Text("选择对话模型"))
            .accessibilityLabel(Text("模型"))
            .popover(isPresented: $picking, arrowEdge: .bottom) {
                ModelPickerPanel(selection: conv.model, reasoning: Binding(
                    get: { conv.reasoning },
                    set: { value in chat.update(conversationId) { $0.reasoning = value }; chat.save() }
                ), effort: Binding(get: { conv.effort }, set: { setModel(conv.model, effort: $0) }), pick: { id in
                    let levels = CLIChatModel.model(id)?.efforts ?? []
                    setModel(id, effort: conv.effort.flatMap { levels.contains($0) ? $0 : nil })
                    // The effort can still be set for a CLI model.
                    if CLIChatModel.parse(id) == nil { picking = false }
                }, manage: {
                    picking = false
                    AppDelegate.current?.app?.openSettings(.cloud)
                })
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    private func setModel(_ id: String, effort: String?) {
        chat.update(conversationId) {
            $0.model = id
            $0.effort = effort
        }
        chat.save()
        UserDefaults.standard.set(id, forKey: "chatPick")
        UserDefaults.standard.set(effort, forKey: "chatEffort")
        prepareCLI()
    }

    private func prepareCLI() {
        guard let conv, CLIChatModel.parse(conv.model) != nil else { return }
        CLIChatModel.prepare(conv.model, effort: conv.effort, directory: conv.workDir)
    }

    /// True when the key was used here. Input methods come first.
    private func press(_ event: NSEvent) -> Bool {
        if typing, let used = skillPicker.press(event) { return used }
        guard typing, SendKey.isReturn(event), let editor = keys.editor, !keys.composing(event) else { return false }
        guard let action = SendKey.current.action(event.modifierFlags) else { return false }
        return keys.take(event) { if action == .newline { editor.insertNewline(nil) } else if !isRunning { sendNow() } }
    }

    /// The first message replaces the input box, and a hand-off leaves the page, before the box could note that it is empty.
    private func clearInput() {
        input = ""
        UnsentText.save("", UnsentText.chat)
    }

    func sendNow() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!t.isEmpty || !images.isEmpty || !docs.isEmpty), reading.isEmpty else { return }
        if let conv, CLIChatModel.parse(conv.model) != nil {
            guard images.isEmpty, docs.isEmpty else {
                docError = String(localized: "命令行助手暂时不能接收附件。请移除附件，或在提示里写上文件路径。")
                return
            }
            if let error = CLIChatModel.handOff(conv.model, effort: conv.effort, prompt: t, directory: conv.workDir) {
                docError = error
                return
            }
            clearInput()
            docError = nil
            AppDelegate.current?.app?.section = .workspace
            return
        }
        chat.selected = conversationId
        chat.send(t, images: images, docs: docs)
        clearInput()
        images = []
        docs = []
        docError = nil
    }
}

/// A starter prompt. Reads as clickable at rest and lifts slightly on hover.
struct SuggestionCard: View {
    let icon: String
    let text: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack {
                    let color = icon == "folder" ? Color.blue : icon == "checklist" ? PelorusTheme.accentText : .purple
                    Image(systemName: icon).foregroundStyle(color)
                        .frame(width: 27, height: 27).background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    Spacer()
                    Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(PelorusTheme.tertiary)
                        .opacity(hovering ? 1 : 0)
                }
                Text(verbatim: text)
                    .font(.callout)
                    .foregroundStyle(PelorusTheme.ink)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2, reservesSpace: true)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Space.m)
            .background(hovering ? PelorusTheme.surfaceMuted : PelorusTheme.surface,
                        in: RoundedRectangle(cornerRadius: Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Radius.card)
                .stroke(hovering ? PelorusTheme.borderStrong : PelorusTheme.border))
            .shadow(color: .black.opacity(hovering ? 0.06 : 0), radius: 8, y: 2)
            .contentShape(RoundedRectangle(cornerRadius: Radius.card))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// Icon when off; icon plus a word in a tinted capsule when on, so the state is readable at a glance.
struct ComposerToggle: View {
    let icon: String
    let title: LocalizedStringKey
    let on: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 13))
            if on { Text(title).font(TypeScale.caption.weight(.medium)) }
        }
        .foregroundStyle(on ? PelorusTheme.accentText : PelorusTheme.subtle)
        .padding(.horizontal, on ? 8 : 0)
        .frame(minWidth: 24, minHeight: 24)
        .background(on ? PelorusTheme.accent.opacity(0.12) : .clear, in: Capsule())
        .contentShape(Capsule())
        .animation(.easeOut(duration: 0.15), value: on)
    }
}

/// One look for every control under the composer: same size, neutral color, a chevron where it opens a menu.
struct ComposerChip: View {
    let icon: String
    let text: String
    var detail: String? = nil
    var maxWidth: CGFloat = 200
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 10, weight: .medium))
            Text(verbatim: text).lineLimit(1).truncationMode(.middle).frame(maxWidth: maxWidth)
            if let detail {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 9)).foregroundStyle(PelorusTheme.tertiary)
                Text(verbatim: detail).lineLimit(1).truncationMode(.middle).frame(maxWidth: 120)
                    .foregroundStyle(PelorusTheme.tertiary)
            }
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(PelorusTheme.tertiary)
        }
        .font(TypeScale.caption.weight(.medium))
        .foregroundStyle(PelorusTheme.subtle)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(PelorusTheme.ink.opacity(hovering ? 0.08 : 0.04), in: Capsule())
        .contentShape(Capsule())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        // In a menu, every icon and text would become a button of its own.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [text, detail].compactMap { $0 }.joined(separator: " · ")))
    }
}

// MARK: - 一条消息

/// 一条消息。不观察 ChatStore: 流式输出时只有内容变了的那条会重新计算 (配合 .equatable())
struct MessageView: View, Equatable {
    let message: ChatMessage
    let toolResult: [String: ToolResult]
    var onRetry: () -> Void = {}
    var actions = MessageActions()
    @State private var showReasoning = false
    @State private var hovering = false
    @State private var editing = false
    @State private var draft = ""

    static func == (a: MessageView, b: MessageView) -> Bool {
        a.message == b.message && a.toolResult == b.toolResult && a.actions.busy == b.actions.busy && a.actions.isLast == b.actions.isLast
            && (a.actions.saveSkill == nil) == (b.actions.saveSkill == nil) && a.actions.undoTurn == b.actions.undoTurn
    }

    func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }

    /// 鼠标移上去才显示, 不占地方 (正在回答时不能编辑/分支)
    @ViewBuilder func actionBar(user: Bool) -> some View {
        HStack(spacing: 12) {
            Button { copy(message.text) } label: { Image(systemName: "doc.on.doc") }
                .help(Text("复制")).accessibilityLabel(Text("复制"))
            if user, actions.edit != nil {
                Button { draft = message.text; editing = true } label: { Image(systemName: "pencil") }
                    .help(Text("编辑后重新发送")).accessibilityLabel(Text("编辑后重新发送"))
            }
            if !user { SpeakButton(id: message.id, text: message.text) }
            if !user, actions.isLast, actions.retry != nil {
                Button { actions.retry?() } label: { Image(systemName: "arrow.clockwise") }
                    .help(Text("重新回答")).accessibilityLabel(Text("重新回答"))
            }
            if actions.branch != nil {
                Button { actions.branch?() } label: { Image(systemName: "arrow.triangle.branch") }
                    .help(Text("从这里分出一个新对话（原对话不变）")).accessibilityLabel(Text("从这里分支"))
            }
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .foregroundStyle(.secondary)
        .disabled(actions.busy)
        .opacity(hovering && !actions.busy ? 1 : 0)
    }

    var body: some View {
        switch message.role {
        case "user":
            HStack {
                Spacer(minLength: 80)
                VStack(alignment: .trailing, spacing: 6) {
                    if let ds = message.docs, !ds.isEmpty {
                        HStack { ForEach(ds) { DocChip(doc: $0) } }
                    }
                    if !message.images.isEmpty {
                        HStack {
                            ForEach(message.images, id: \.self) { p in
                                if let img = ThumbCache.image(p) {
                                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(maxHeight: 140)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }
                        }
                    }
                    if editing {
                        VStack(alignment: .trailing, spacing: 6) {
                            TextEditor(text: $draft)
                                .font(.body).scrollContentBackground(.hidden)
                                .frame(minWidth: 320, minHeight: 60, maxHeight: 200)
                                .padding(6)
                                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                            HStack {
                                Text("后面的回答会被替换").font(.caption).foregroundStyle(.secondary)
                                Button("取消") { editing = false }
                                Button("发送") {
                                    let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    editing = false
                                    if !t.isEmpty { actions.edit?(t) }
                                }
                                .keyboardShortcut(.return, modifiers: .command)
                                .buttonStyle(.pelorusPrimary)
                            }
                        }
                    } else if !message.text.isEmpty {
                        Text(message.text).textSelection(.enabled)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                            .background(PelorusTheme.userBubble)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(PelorusTheme.border))
                    }
                    if !editing { actionBar(user: true) }
                }
            }
            .onHover { hovering = $0 }
        case "assistant":
            VStack(alignment: .leading, spacing: 8) {
                if !message.reasoning.isEmpty {
                    DisclosureGroup(isExpanded: $showReasoning) {
                        Text(message.reasoning).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    } label: { Label("思考过程", systemImage: "brain").font(.caption).foregroundStyle(.secondary) }
                }
                if !message.text.isEmpty { MarkdownText(text: message.text) }
                if let m = message.model {
                    Label(String(localized: "快速模型回答 · \(ModelManager.shared.model(m)?.displayName ?? m)"), systemImage: "bolt.fill")
                        .font(.caption2).foregroundStyle(.secondary)
                        .help(Text("这个问题比较简单，自动交给了快速模型（可在模型页的「加速」里关闭）"))
                }
                ForEach(message.toolCalls) { call in
                    if call.name == "plan" { AgentPlanCard(call: call) } else { ToolCallCard(call: call, result: toolResult[call.id] ?? ToolResult(state: .running)) }
                }
                if let e = message.error {
                    HStack(alignment: .top) {
                        Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(PelorusTheme.amber).textSelection(.enabled)
                        Button("重试") { onRetry() }
                    }
                }
                if message.stuck == true, actions.isLast, !actions.busy, let retryWith = actions.retryWith { StuckBar(retryWith: retryWith) }
                if let t = actions.undoTurn, !actions.busy { UndoButton(turn: t) }
                if let save = actions.saveSkill, !actions.busy {
                    Button { save() } label: { Label("把这次的做法存成技能，下次一句话就能用", systemImage: "sparkles") }
                        .buttonStyle(.link).font(.callout)
                }
                if !message.text.isEmpty { actionBar(user: false) }
            }
            .onHover { hovering = $0 }
        default:
            EmptyView()  // tool 结果显示在 ToolCallCard 里
        }
    }
}

struct ToolCallCard: View {
    let call: ToolCall
    let result: ToolResult
    @State private var open = false

    var title: String { Self.describe(call) }

    /// 工具调用的一句话说明 (卡片标题; 子助手的进度也用它)
    static func describe(_ original: ToolCall) -> String {
        let call = Tools.normalize(original)   // 合并写法 (如 browser_open 不填 url) 显示成实际做的事
        let a = call.args
        switch call.name {
        case "run_shell": return String(localized: "执行命令") + "  " + (a["command"] as? String ?? "")
        case "list_directory": return String(localized: "查看文件夹") + "  " + (a["path"] as? String ?? "")
        case "read_file": return String(localized: "读取文件") + "  " + (a["path"] as? String ?? "")
        case "write_file": return String(localized: "写入文件") + "  " + (a["path"] as? String ?? "")
        case "photo_edit": return String(localized: "AI 修图") + "  " + ((a["paths"] as? [String])?.joined(separator: ", ") ?? "")
        case "notify_user": return String(localized: "发送通知") + "  " + (a["title"] as? String ?? "")
        case "web_search": return String(localized: "上网搜索") + "  " + (a["query"] as? String ?? "")
        case "generate_video": return String(localized: "生成视频") + "  " + (a["prompt"] as? String ?? "")
        case "ego_open": return "Ego Lite · " + (a["url"] as? String ?? a["action"] as? String ?? String(localized: "读取网页"))
        case "browser_open": return String(localized: "打开网页") + "  " + (a["url"] as? String ?? "")
        case "browser_click", "ego_click": return String(localized: "点击网页元素") + "  #\(a["element_id"] as? Int ?? 0)"
        case "browser_type": return String(localized: "在网页输入") + "  " + (a["text"] as? String ?? "")
        case "browser_back": return String(localized: "返回上一页")
        case "browser_read": return String(localized: "读取网页")
        case "memory_save": return String(localized: "记住") + "  " + (a["text"] as? String ?? "")
        case "memory_delete": return String(localized: "忘记一条记忆")
        case "use_skill": return String(localized: "使用技能") + "  " + (a["name"] as? String ?? "")
        case "create_skill": return String(localized: "保存新技能") + "  " + (a["name"] as? String ?? "")
        case "edit_file": return String(localized: "修改文件") + "  " + (a["path"] as? String ?? "")
        case "delegate": return String(localized: "交给子助手") + "  " + String((a["task"] as? String ?? "").prefix(80))
        case "plan": return String(localized: "计划")
        case "search_files": return String(localized: "搜索文件") + "  " + ([a["text"], a["name"]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? "")
        case let name where OfficeTools.names.contains(name): return OfficeTools.title(name) + "  " + (a["query"] as? String ?? a["subject"] as? String ?? a["title"] as? String ?? "")
        default:
            if let t = MCPManager.shared.tool(call.name) { return "🧩 " + t.server + " · " + t.title }
            return call.name
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: result.state.icon).frame(width: 18).foregroundStyle(result.state.color).accessibilityHidden(true)
                    Text(title).font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    // The usual case needs no words.
                    if result.state != .done, result.state != .running {
                        Text(verbatim: result.state.name).font(.callout).foregroundStyle(result.state.color).fixedSize()
                    }
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption)
                }
            }
            .buttonStyle(.plain).accessibilityLabel(Text(verbatim: title)).accessibilityValue(Text(verbatim: result.state.name))
            if open, let text = result.text {
                ScrollView {
                    Text(verbatim: text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
        .background(PelorusTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
    }
}

/// plan 工具: 显示成一张清单 (做完的打勾, 正在做的高亮)
struct AgentPlanCard: View {
    let call: ToolCall

    var body: some View {
        let steps = PlanState.steps(call.args)
        let cur = PlanState.current(call.args)
        let done = cur == 0 || cur > steps.count
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("计划", systemImage: "list.bullet.clipboard").font(.callout.weight(.semibold))
                Spacer()
                Text(done ? String(localized: "已完成") : String(localized: "第 \(String(cur))/\(String(steps.count)) 步"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                let state = done || i + 1 < cur ? 2 : (i + 1 == cur ? 1 : 0)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: state == 2 ? "checkmark.circle.fill" : state == 1 ? "arrow.right.circle.fill" : "circle")
                        .foregroundStyle(state == 2 ? PelorusTheme.live : state == 1 ? PelorusTheme.accentText : Color.secondary)
                    Text(verbatim: s).font(.callout)
                        .foregroundStyle(state == 0 ? .secondary : .primary)
                        .fontWeight(state == 1 ? .medium : .regular)
                }
            }
        }
        .padding(12)
        .background(PelorusTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
        .accessibilityElement(children: .combine)
    }
}

/// 本地模型这一轮没能顺利完成: 建议换更强的 (云端) 模型重试
struct StuckBar: View {
    @ObservedObject var models = ModelManager.shared
    @EnvironmentObject var app: AppState
    let retryWith: (String) -> Void

    var body: some View {
        let cloud = models.cloudModels
        HStack(spacing: 8) {
            Image(systemName: "lightbulb").foregroundStyle(PelorusTheme.amber)
            if cloud.isEmpty {
                Text("这个任务对本地模型有点难。在「设置 › 云端 API」添加服务商后，可以交给更强的模型来做。")
                    .font(.callout).foregroundStyle(.secondary)
                Button("去添加") { app.openSettings(.cloud) }
            } else {
                Text("这个任务对本地模型有点难，要换更强的云端模型重试吗？").font(.callout).foregroundStyle(.secondary)
                if cloud.count == 1, let m = cloud.first {
                    Button(String(localized: "用 \(m.displayName) 重试")) { retryWith(m.id) }
                } else {
                    Menu("换模型重试") {
                        ForEach(cloud) { m in Button(m.displayName) { retryWith(m.id) } }
                    }
                    .fixedSize()
                }
            }
        }
        .padding(8)
        .background(PelorusTheme.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct ApprovalCard: View {
    @EnvironmentObject var chat: ChatStore
    let approval: PendingApproval

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("AI 想要执行这个操作，允许吗？", systemImage: "exclamationmark.shield").font(.headline)
            Text(approval.summary)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("允许") { chat.answerApproval(approval.id, true) }.keyboardShortcut(chat.approvals.count == 1 && !OfficeTools.asking.contains(approval.call.name) ? KeyboardShortcut(.return, modifiers: []) : nil)
                    .buttonStyle(.pelorusPrimary)
                if !approval.call.name.hasPrefix("ego_"), !OfficeTools.names.contains(approval.call.name), chat.conversations.first(where: { $0.id == approval.conversationId })?.office != true {
                    Button("本对话都允许") { chat.answerApproval(approval.id, true, always: true) }
                }
                Button("拒绝", role: .cancel) { chat.answerApproval(approval.id, false) }.keyboardShortcut(chat.approvals.count == 1 ? KeyboardShortcut(.escape, modifiers: []) : nil)
            }
        }
        .padding(12)
        .background(PelorusTheme.amber.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.amber.opacity(0.5)))
    }
}

/// 助手页右上角: 操作电脑 开关 + 权限
struct ComputerControlButton: View {
    @ObservedObject var cc = ComputerControl.shared
    var body: some View {
        Button { cc.showPanel.toggle() } label: {
            Label("操作电脑", systemImage: cc.enabled ? "cursorarrow.click.badge.clock" : "cursorarrow.click")
                .foregroundStyle(cc.enabled ? PelorusTheme.accentText : PelorusTheme.subtle)
        }
        .help(Text("让 AI 操作 Mac 上的程序（快捷指令、AppleScript、点击按钮、输入文字）"))
        .popover(isPresented: $cc.showPanel, arrowEdge: .bottom) { ComputerControlPanel() }
    }
}


// MARK: - 上下文用量 / 压缩

/// 输入框下面的一行: 上下文用了多少、上次回答的速度、压缩按钮
struct ContextBar: View {
    @EnvironmentObject var chat: ChatStore
    @ObservedObject var models = ModelManager.shared
    let conv: Conversation
    let running: Bool
    var compact: Bool = false

    var body: some View {
        let limit = chat.contextLimits[conv.model] ?? 0
        let used = conv.messages.isEmpty ? 0 : chat.usedTokens(conv)
        let frac = limit > 0 ? Double(used) / Double(limit) : 0
        let threshold = ModelManager.compressThreshold(limit)
        let nearly = limit > 0 && Double(used) > Double(threshold) * 0.8
        HStack(spacing: 8) {
            if !compact, let notes = ProjectNotes.files(workDir: conv.workDir).last, conv.agent {
                Label("项目说明", systemImage: "doc.text")
                    .lineLimit(1)
                    .help(Text(verbatim: notes.path))
                    .onTapGesture { NSWorkspace.shared.open(notes) }
            }
            if limit > 0 && !conv.messages.isEmpty {
                HStack(spacing: 4) {
                    UsageBar(fraction: frac, height: 5).frame(width: compact ? 44 : 70)
                    Text(compact ? "\(Self.k(used))/\(Self.k(limit))" : "上下文 \(Self.k(used)) / \(Self.k(limit))")
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("上下文用量"))
                .accessibilityValue(Text("\(String(Int(frac * 100)))%，\(Self.k(used)) / \(Self.k(limit))"))
                .help(Text("这个对话发给 AI 的内容大约占了模型上下文的 \(String(Int(frac * 100)))%。越长越慢；超过 \(Self.k(threshold)) 时会自动压缩较早的对话（可在模型页关闭）。"))
            }
            if !compact, let st = conv.lastStats, st.promptTokens > 0 {
                Text(statsText(st)).lineLimit(1).truncationMode(.tail)
                    .help(Text("上一次回答：开始回答前读提示词用的时间；括号里是直接复用缓存、不用重新读的比例；后面是输出速度。"))
            }
            if !compact { Spacer(minLength: 4) }
            if conv.summary != nil {
                Button("取消压缩") { chat.uncompress(conv.id) }
                    .buttonStyle(.link).disabled(running)
                    .lineLimit(1)
                    .help(Text("之后发给 AI 的又是完整对话"))
            }
            Button {
                Task { await chat.compress(conv.id) }
            } label: {
                if chat.compressing.contains(conv.id) {
                    ProgressView().controlSize(.mini)
                } else if compact {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                } else {
                    Label("压缩对话", systemImage: "arrow.down.right.and.arrow.up.left").lineLimit(1)
                }
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(chat.compressing.contains(conv.id) ? Text("正在压缩对话") : Text("压缩对话"))
            .disabled(running || chat.compressing.contains(conv.id) || chat.compressibleRange(conv) == nil)
            .help(Text("让 AI 把较早的对话写成摘要，只保留最近两轮原文，回答更快。至少要有 3 轮对话才能压缩。"))
        }
        .font(compact ? .caption2 : .caption)
        .foregroundStyle(nearly ? AnyShapeStyle(PelorusTheme.amber) : AnyShapeStyle(.secondary))
    }

    func statsText(_ st: ChatStats) -> String {
        var p: [String] = []
        let hit = st.promptTokens > 0 ? Int(Double(st.cachedTokens) / Double(st.promptTokens) * 100) : 0
        if st.promptSeconds > 0 {
            let sec = String(format: "%.1f", st.promptSeconds)
            p.append(hit > 0 ? String(localized: "读提示 \(sec) 秒（缓存 \(String(hit))%）") : String(localized: "读提示 \(sec) 秒"))
        }
        if st.tokensPerSecond > 0 { p.append(String(localized: "\(String(Int(st.tokensPerSecond.rounded()))) token/秒")) }
        return p.joined(separator: " · ")
    }

    static func k(_ n: Int) -> String { n >= 1000 ? String(format: "%.1fK", Double(n) / 1000).replacingOccurrences(of: ".0K", with: "K") : String(n) }
}

/// 消息列表里压缩到哪儿的分隔线, 点开能看摘要
struct CompressedDivider: View {
    @EnvironmentObject var chat: ChatStore
    let conversationId: UUID
    let summary: String
    let tokens: [Int]?
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Rectangle().fill(.quaternary).frame(height: 1)
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                    Text(label).lineLimit(1)
                    Image(systemName: open ? "chevron.up" : "chevron.down")
                    Rectangle().fill(.quaternary).frame(height: 1)
                }
                .font(.caption).foregroundStyle(.secondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                Text(summary).font(.callout).textSelection(.enabled)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
            }
        }
    }

    var label: String {
        if let t = tokens, t.count == 2 {
            return String(localized: "以上对话已压缩成摘要（\(ContextBar.k(t[0])) → \(ContextBar.k(t[1])) token）")
        }
        return String(localized: "以上对话已压缩成摘要")
    }
}


/// 消息里的图片缩略图缓存 (不用每次刷新都从硬盘读)
enum ThumbCache {
    nonisolated(unsafe) static let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 200; return c }()
    static func image(_ path: String) -> NSImage? {
        if let i = cache.object(forKey: path as NSString) { return i }
        guard let i = NSImage(contentsOfFile: path) else { return nil }
        cache.setObject(i, forKey: path as NSString)
        return i
    }
}


// MARK: - 流式输出 (只有这些小视图观察 LiveStream)

/// 一条消息: 正在输出时显示 live 里的内容
struct LiveMessage: View {
    @ObservedObject var live: LiveStream
    let message: ChatMessage
    let toolResult: [String: ToolResult]
    let onRetry: () -> Void
    var actions = MessageActions()

    var body: some View {
        if let p = live.parts[message.id] {
            var m = message
            let _ = { m.text = p.text; m.reasoning = p.reasoning }()
            MessageView(message: m, toolResult: toolResult, onRetry: onRetry)
        } else {
            MessageView(message: message, toolResult: toolResult, onRetry: onRetry, actions: actions).equatable()
        }
    }
}

/// 消息下面的小按钮: 复制、编辑后重发、从这里分支、重新回答
struct MessageActions {
    var busy = false
    var isLast = false
    var edit: ((String) -> Void)?
    var branch: (() -> Void)?
    var retry: (() -> Void)?
    var retryWith: ((String) -> Void)?
    var undoTurn: UUID?
    var saveSkill: (() -> Void)?
}

struct ThinkingIndicator: View {
    @ObservedObject var live: LiveStream
    let last: ChatMessage?
    var conversationId: UUID? = nil
    var body: some View {
        let streaming = last.flatMap { live.parts[$0.id] }.map { !$0.text.isEmpty } ?? false
        if let id = conversationId, let s = live.status[id] {
            HStack { ProgressView().controlSize(.small); Text(s).foregroundStyle(.secondary) }
        } else if !streaming && (last?.role != "assistant" || (last?.text.isEmpty ?? true)) {
            HStack { ProgressView().controlSize(.small); Text("思考中…").foregroundStyle(.secondary) }
        }
    }
}

/// 输出时自动滚到底 (节流: 最多每 0.25 秒一次)
struct LiveScroller: View {
    @ObservedObject var live: LiveStream
    let proxy: ScrollViewProxy
    @State private var last = Date.distantPast
    var body: some View {
        Color.clear.onChange(of: live.parts.values.map(\.text.count).reduce(0, +)) { _, _ in
            guard Date().timeIntervalSince(last) > 0.25 else { return }
            last = Date()
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

/// 附件文档的小卡片: 文件名、字数 / 页数; 点一下用默认程序打开原文件
struct DocChip: View {
    let doc: DocAttachment
    var onRemove: (() -> Void)? = nil

    var icon: String {
        switch (doc.name as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "xlsx", "xlsm", "csv", "tsv": return "tablecells"
        case "pptx": return "rectangle.on.rectangle"
        case "docx", "doc", "rtf", "odt": return "doc.text"
        default: return "doc.plaintext"
        }
    }

    var detail: String {
        var p: [String] = []
        if let n = doc.pages { p.append(String(localized: "\(n) 页")) }
        // 中文界面用「万字」, 其他语言写成 31,346 这样的完整数字
        let zh = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") ?? true
        p.append(zh && doc.chars >= 10_000 ? String(format: "%.1f 万字", Double(doc.chars) / 10_000)
                 : String(localized: "\(doc.chars.formatted()) 字"))
        if doc.isLong { p.append(String(localized: "长文档")) }
        return p.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(doc.name).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption2).foregroundStyle(.secondary)
            }
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("移除 \(doc.name)"))
            }
        }
        .font(.callout)
        .frame(maxWidth: 240, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .help(doc.note ?? doc.source)
        .onTapGesture {
            if FileManager.default.fileExists(atPath: doc.source) { NSWorkspace.shared.open(URL(fileURLWithPath: doc.source)) }
        }
    }
}


/// 朗读这条回答 / 停止朗读
struct SpeakButton: View {
    @ObservedObject var speaker = Speaker.shared
    let id: UUID
    let text: String
    var body: some View {
        let on = speaker.speaking == id
        Button { speaker.toggle(id, text) } label: { Image(systemName: on ? "stop.circle" : "speaker.wave.2") }
            .help(on ? Text("停止朗读") : Text("朗读")).accessibilityLabel(on ? Text("停止朗读") : Text("朗读"))
    }
}

/// 说话时, 在输入框上面实时显示识别出的文字
struct DictationPreview: View {
    @ObservedObject var d = Dictation.shared
    var body: some View {
        if d.listening {
            HStack(spacing: 6) {
                Image(systemName: "waveform").foregroundStyle(PelorusTheme.danger).symbolEffect(.variableColor, isActive: true)
                Text(d.partial.isEmpty ? String(localized: "正在听…") : d.partial).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 4)
        }
    }
}


/// 撤销这一轮任务的文件改动 (先确认)
struct UndoButton: View {
    @ObservedObject var undo = UndoStore.shared
    let turn: UUID
    @State private var confirm = false
    @State private var result: String?

    var body: some View {
        if let r = undo.record(for: turn) {
            Button { confirm = true } label: { Label("撤销这次的文件改动", systemImage: "arrow.uturn.backward") }
                .buttonStyle(.link).font(.callout)
                .confirmationDialog(Text("撤销这次任务对文件做的所有改动？"), isPresented: $confirm) {
                    Button("撤销改动", role: .destructive) { result = undo.undo(turn) }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text(!r.dirs.isEmpty ? String(localized: "这些文件夹会恢复成任务开始前的样子：\(r.dirs.keys.sorted().map { ($0 as NSString).lastPathComponent }.joined(separator: "、"))。现在的内容移到废纸篓。")
                                       : String(localized: "AI 写过、改过的文件会恢复成原来的样子，现在的版本移到废纸篓。"))
                }
        } else if let result {
            Text(result).font(.caption).foregroundStyle(.secondary)
        }
    }
}
