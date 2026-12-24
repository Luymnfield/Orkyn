import SwiftUI
import ToolulaCore

/// The newest commits of the branch, with the lines that connect them. A click shows what a commit changed.
struct GitHistoryView: View {
    let commits: [GitCommit]
    let more: (() -> Void)?
    let open: (GitCommit) -> Void
    private static let step: CGFloat = 9, columns = 5

    var body: some View {
        let lanes = GitLanes.of(commits)
        let widest = min(Self.columns, 1 + (lanes.flatMap { [$0.column] + $0.passing + $0.below }.max() ?? 0))
        VStack(alignment: .leading, spacing: 4) {
            Text("历史").font(.callout.weight(.medium))
            VStack(spacing: 0) {
                ForEach(Array(zip(commits, lanes)), id: \.0.id) { commit, lane in
                    Button { open(commit) } label: { row(commit, lane, CGFloat(widest) * Self.step + 5) }
                        .buttonStyle(.plain)
                        .help(Text(verbatim: "\(commit.id.prefix(8)) · \(commit.author) · \(commit.date.formatted(date: .abbreviated, time: .shortened))\n\(commit.subject)"))
                        .contextMenu {
                            Button("复制提交编号") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(commit.id, forType: .string)
                            }
                        }
                }
            }
            if let more { Button("显示更多", action: more).buttonStyle(.plain).font(.caption).foregroundStyle(PelorusTheme.accentText) }
        }
    }

    private func row(_ commit: GitCommit, _ lane: GitLanes, _ width: CGFloat) -> some View {
        HStack(spacing: 6) {
            Canvas { context, size in
                func x(_ column: Int) -> CGFloat { 6 + CGFloat(column) * Self.step }
                func line(_ from: CGPoint, _ to: CGPoint) {
                    var path = Path()
                    path.move(to: from)
                    let half = (from.y + to.y) / 2
                    path.addCurve(to: to, control1: CGPoint(x: from.x, y: half), control2: CGPoint(x: to.x, y: half))
                    context.stroke(path, with: .color(PelorusTheme.borderStrong), lineWidth: 1.5)
                }
                let center = CGPoint(x: x(lane.column), y: size.height / 2)
                for column in lane.passing { line(CGPoint(x: x(column), y: 0), CGPoint(x: x(column), y: size.height)) }
                for column in lane.above { line(CGPoint(x: x(column), y: 0), center) }
                for column in lane.below { line(center, CGPoint(x: x(column), y: size.height)) }
                let dot = Path(ellipseIn: CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7))
                context.fill(dot, with: .color(commit.unpushed ? PelorusTheme.canvas : PelorusTheme.subtle))
                context.stroke(dot, with: .color(commit.unpushed ? PelorusTheme.accent : PelorusTheme.subtle), lineWidth: 1.5)
            }.frame(width: width).clipped().accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: commit.subject).font(.callout).foregroundStyle(PelorusTheme.ink).lineLimit(1).truncationMode(.tail)
                HStack(spacing: 5) {
                    (Text(verbatim: commit.author + " · ") + Text(commit.date, format: .relative(presentation: .named))).lineLimit(1)
                    if commit.unpushed { Text("未推送").foregroundStyle(PelorusTheme.accentText).fixedSize() }
                    if let name = commit.names.first {
                        Text(verbatim: name).lineLimit(1).truncationMode(.middle).padding(.horizontal, 5)
                            .background(PelorusTheme.surface, in: Capsule()).help(Text(verbatim: commit.names.joined(separator: "\n")))
                    }
                }.font(.caption2).foregroundStyle(PelorusTheme.subtle)
            }
            Spacer(minLength: 0)
        }.frame(height: 38).contentShape(Rectangle())
    }
}

/// Changes that were put aside, with one button to get them back.
struct GitShelvesView: View {
    let shelves: [GitShelf]
    let back: (GitShelf) -> Void
    let delete: (GitShelf) -> Void
    static func name(_ shelf: GitShelf) -> String { shelf.title.isEmpty ? String(localized: "没有说明的改动") : shelf.title }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("放在一边的改动").font(.callout.weight(.medium))
            ForEach(shelves) { shelf in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: Self.name(shelf)).font(.callout).lineLimit(1).truncationMode(.tail)
                        (Text(shelf.date, format: .relative(presentation: .named)) + Text(verbatim: shelf.branch.isEmpty ? "" : " · " + shelf.branch))
                            .font(.caption2).foregroundStyle(PelorusTheme.subtle).lineLimit(1).truncationMode(.middle)
                    }.help(Text(verbatim: Self.name(shelf)))
                    Spacer(minLength: 0)
                    Button("放回来") { back(shelf) }.fixedSize()
                    Button { delete(shelf) } label: { Image(systemName: "trash").frame(width: 18, height: 17) }
                        .help("删除这份改动").accessibilityLabel(Text("删除这份改动"))
                }.controlSize(.small).padding(.vertical, 4).padding(.horizontal, 6)
                    .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}

/// Who wrote the line with the cursor. Quiet, in the foot of the editor.
struct LineAuthor: View {
    let root: String
    let path: String
    let line: Int
    /// The text on the disk. With unsaved edits the lines no longer match.
    let text: String
    let revision: UUID
    let open: (String) -> Void
    @State private var blame: GitBlame?
    private struct Key: Hashable { let path: String, text: Int, revision: UUID }

    var body: some View {
        // A stack, not a group: an empty group would never start reading.
        HStack(spacing: 0) {
            if let source = blame?.source(line: line) {
                if source.uncommitted { Text("这一行还没提交") }
                else {
                    Button { open(source.id) } label: {
                        Text(verbatim: source.author + " · ") + Text(source.date, format: .relative(presentation: .named)) + Text(verbatim: " · " + source.subject)
                    }.buttonStyle(.plain).truncationMode(.tail).help("查看这一行所在的提交")
                }
            }
        }
        .task(id: Key(path: path, text: text.hashValue, revision: revision)) {
            let git = GitWorkbench(root: root), path = path
            // New files and folders without Git have no authors.
            let fresh = await Task.detached { try? git.blame(path) }.value
            if !Task.isCancelled { blame = fresh }
        }
    }
}
