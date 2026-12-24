import SwiftUI
import ToolulaCore

/// Search follows the destination's selection instead of opening a tab behind the current page.
struct SidebarSearch: View {
    @ObservedObject var workbench: WorkbenchState
    @Binding var open: Bool
    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var app: AppState
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var scope = Scope.all
    @State private var agents: [Result] = []

    private enum Scope { case all, project, coding }
    private struct Result: Identifiable {
        let session: AgentHistoryItem
        let tree: WorktreeRecord
        var id: UUID { session.id }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                TextField("搜索会话", text: $query).textFieldStyle(.roundedBorder).focused($focused)
                Button { open = false } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(Text("关闭搜索"))
            }
            Picker("搜索范围", selection: $scope) {
                Text("全部").tag(Scope.all)
                if workbench.selectedWorktree != nil { Text("当前项目").tag(Scope.project) }
                Text("编程会话").tag(Scope.coding)
            }
            .labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading)
            Button {
                open = false
                app.taskSearch = true
                app.showPalette = true
            } label: {
                HStack {
                    Label("搜索任务…", systemImage: "list.bullet")
                    Spacer()
                    ShortcutText(.taskSearch).font(.caption)
                }
            }.buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
            results
        }
        .padding(.horizontal, 12)
        .onAppear { focused = true }
        .onExitCommand { open = false }
        .task(id: workbench.worktrees.map(\.id)) {
            let trees = workbench.worktrees
            guard let db = CoreBridge.shared.database else { return }
            agents = await Task.detached(priority: .userInitiated) {
                trees.flatMap { tree in
                    ((try? db.agentHistory(worktreeId: tree.id)) ?? []).map { Result(session: $0, tree: tree) }
                }
            }.value
        }
    }

    private var results: some View {
        let paths = Set(workbench.worktrees.filter { $0.projectId == workbench.selectedWorktree?.projectId }.map(\.path))
        let conversations: [(Conversation, String)] = chat.conversations.compactMap { c in
            guard scope != .coding, !c.messages.isEmpty, scope != .project || paths.contains(c.workDir),
                  let match = ChatSearch.match(c, query) else { return nil }
            return (c, match)
        }
        let coding = agents.filter { item in
            (scope != .project || paths.contains(item.tree.path)) &&
                (query.isEmpty || (item.session.provider.name + " " + item.session.title).localizedCaseInsensitiveContains(query))
        }
        let indexed = Set(agents.map(\.id))
        let local = (workbench.worktrees.filter { scope != .project || paths.contains($0.path) }
            .flatMap { workbench.localSessions(for: $0) } + (scope == .project ? [] : workbench.unclaimedLocal))
            .filter { item in
                !indexed.contains(item.id) && (query.isEmpty ||
                    (item.title + " " + item.directory + " " + item.provider.name).localizedCaseInsensitiveContains(query))
            }.sorted { $0.updatedAt > $1.updatedAt }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if conversations.isEmpty && coding.isEmpty && local.isEmpty {
                    Text("没有找到匹配的结果").font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
                ForEach(conversations, id: \.0.id) { c, match in
                    Button {
                        open = false
                        app.openChat(c, chat: chat)
                    } label: {
                        row(c.title.isEmpty ? String(localized: "新对话") : c.title, match)
                    }
                }
                ForEach(coding) { item in
                    Button {
                        open = false
                        app.section = .workspace
                        workbench.selectedWorktreeId = item.tree.id
                        workbench.openAgent(item.session.provider, id: item.id)
                    } label: {
                        row(item.session.title, item.session.provider.name + " · " + item.tree.name)
                    }
                }
                if !local.isEmpty {
                    Text("本机会话").font(.caption.weight(.medium)).foregroundStyle(PelorusTheme.subtle)
                    ForEach(local) { item in
                        Button {
                            open = false
                            app.section = .workspace
                            let owner = workbench.worktrees.first { tree in
                                workbench.localSessions(for: tree).contains { $0.id == item.id }
                            }
                            Task { await workbench.openLocalSession(item, from: owner) }
                        } label: {
                            row(item.title, item.provider.name + " · " + (item.directory as NSString).lastPathComponent)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func row(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(.callout).lineLimit(1)
            if !detail.isEmpty {
                Text(verbatim: detail).font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(2)
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
    }
}
