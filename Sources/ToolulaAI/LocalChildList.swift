import SwiftUI
import ToolulaCore

struct LocalChildList: View {
    let session: ExternalAgentSession
    @State private var expanded = false
    @State private var reading: LocalChild?
    var body: some View {
        if !session.children.isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(session.children) { child in
                    Button { reading = child } label: {
                        HStack {
                            Image(systemName: "arrow.turn.down.right")
                            Text(verbatim: child.title).lineLimit(1)
                            Spacer()
                        }.padding(.vertical, 3).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(Text(verbatim: child.title))
                }
            } label: {
                Text("子对话与子任务（\(String(session.children.count))）").foregroundStyle(PelorusTheme.accentText)
            }.font(.callout).padding(.leading, 14)
            .sheet(item: $reading) { child in ChildTranscript(child: child) }
        }
    }
}

private struct ChildTranscript: View {
    let child: LocalChild
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [AgentEntry]?
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(verbatim: child.title).font(.headline).lineLimit(2)
                Spacer()
                Text("只读").foregroundStyle(.secondary)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let error { Text(verbatim: error) }
            else if let entries {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if entries.isEmpty { Text("暂无消息") }
                        ForEach(entries) { entry in
                            VStack(alignment: .leading) {
                                Text(verbatim: entry.kind.rawValue).font(.caption).foregroundStyle(PelorusTheme.accentText)
                                Text(verbatim: entry.text).textSelection(.enabled)
                                if !entry.detail.isEmpty { Text(verbatim: entry.detail).textSelection(.enabled).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            } else { ProgressView() }
            Spacer(minLength: 0)
        }.padding(20).frame(width: 650, height: 520).task(id: child.id) {
            do { entries = try await Task.detached(priority: .utility) { try child.read() }.value }
            catch { self.error = error.localizedDescription }
        }
    }
}
