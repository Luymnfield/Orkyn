import SwiftUI
import ToolulaCore

struct GitHubResourceCenter: View {
    private let client = GitHubResources()
    private let library = ResourceLibrary(layout: CoreBridge.shared.layout)
    @State private var address = ""
    @State private var ref = ""
    @State private var current: ResourceRevision?
    @State private var saved = [SavedResource]()
    @State private var reviewed = false
    @State private var work: Task<Void, Never>?
    @State private var problem: String?
    @State private var deleting: SavedResource?

    init(initial: ResourceRevision? = nil) {
        _current = State(initialValue: initial)
        _address = State(initialValue: initial?.repository ?? "")
        _ref = State(initialValue: initial?.revision ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("GitHub 资源中心", systemImage: "shippingbox").font(TypeScale.title)
                TextField("仓库地址或 owner/repo", text: $address)
                TextField("分支、标签或提交号", text: $ref).frame(width: 160)
                Button("检查版本") { inspect(address, ref) }
                    .buttonStyle(.pelorusPrimary).disabled(address.isEmpty)
            }
            .onSubmit { inspect(address, ref) }
            .textFieldStyle(.roundedBorder).padding().disabled(work != nil)
            PaneLine()
            HStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("探索项目").font(.headline).padding(8)
                        ForEach(["remotion-dev/remotion", "migueldeicaza/SwiftTerm", "FFmpeg/FFmpeg"], id: \.self) { repo in
                            row(repo, subtitle: repo, selected: current?.repository == repo && local == nil) {
                                inspect(repo, "")
                            }
                        }
                        PaneLine().padding(.vertical, 8)
                        Text("本地资源").font(.headline).padding(8)
                        if saved.isEmpty {
                            Text("尚未保存版本").foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 8)
                        }
                        ForEach(saved) { item in
                            row(item.resource.repository, subtitle: String(item.resource.commit.prefix(12)),
                                selected: item.id == current?.id) { select(item.resource) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }.frame(width: 224).background(PelorusTheme.sidebar).disabled(work != nil)
                PaneLine()
                VStack(spacing: 0) {
                    if let work {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("正在处理…")
                            Spacer()
                            Button("取消") { work.cancel() }
                        }.padding()
                    }
                    if let problem {
                        Text(verbatim: problem).foregroundStyle(PelorusTheme.danger)
                            .textSelection(.enabled).padding()
                    }
                    if let item = current {
                        detail(item).id(item.id).disabled(work != nil)
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "shippingbox").font(.system(size: 38)).foregroundStyle(PelorusTheme.accent)
                            Text("先查看许可，再保存源码").font(TypeScale.display)
                            Text("选择左侧项目或输入公开仓库地址。版本留空时检查默认分支。")
                            Text("仅保存 ZIP，不解压、不安装、不运行。上限 512 MiB。")
                        }.multilineTextAlignment(.center).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.frame(minWidth: 0, maxWidth: .infinity)
            }
        }
        .frame(minWidth: 790, idealWidth: 900, maxWidth: .infinity, minHeight: 490)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .task {
            do { saved = try await library.list() } catch { problem = error.localizedDescription }
        }
        .onDisappear { work?.cancel() }
        .alert("移除此版本及其许可记录？", isPresented: Binding(get: { deleting != nil },
                set: { if !$0 { deleting = nil } }), presenting: deleting) { entry in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                run {
                    try await library.remove(entry)
                    saved.removeAll { $0.id == entry.id }
                    current = nil
                }
            }
        } message: { entry in Text(verbatim: entry.id) }
    }

    private var local: SavedResource? { saved.first { $0.id == current?.id } }

    private func row(_ repo: String, subtitle: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: String(repo.split(separator: "/").last ?? "")).font(.headline)
                Text(verbatim: subtitle).font(.caption).foregroundStyle(PelorusTheme.subtle)
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(9)
                .background(selected ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func detail(_ item: ResourceRevision) -> some View {
        let terms = item.license
        let caution = terms.category != .permissive
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(verbatim: item.repository).font(TypeScale.display).textSelection(.enabled)
                    Spacer()
                    if let url = item.source { Link("GitHub ↗", destination: url) }
                }
                Text(verbatim: item.commit).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(PelorusTheme.subtle)
                Text(verbatim: item.summary).lineLimit(3).textSelection(.enabled)
                if !item.markers.isEmpty {
                    Text(verbatim: item.markers.joined(separator: "   ·   ")).foregroundStyle(PelorusTheme.accent).bold()
                }
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Label(terms.title, systemImage: caution ? "exclamationmark.triangle" : "doc.text")
                            .font(.headline).foregroundStyle(caution ? PelorusTheme.amber : PelorusTheme.ink)
                        Spacer()
                        if let url = item.licenseURL, !terms.paths.isEmpty {
                            Link("核对原文 ↗", destination: url)
                        }
                    }
                    Text(terms.guidance).fixedSize(horizontal: false, vertical: true)
                    if !terms.paths.isEmpty {
                        Text(verbatim: (terms.paths + (terms.notice ? ["NOTICE"] : [])).joined(separator: "  ·  "))
                            .font(.caption).textSelection(.enabled)
                    }
                    if !terms.text.isEmpty {
                        DisclosureGroup("查看首份许可文件") { excerpt(terms.text, height: 210) }
                    }
                    Text("仅初查根目录，未审查依赖、素材或子目录。使用或分发前请核对完整条款。")
                        .foregroundStyle(PelorusTheme.subtle).font(.callout)
                }.padding().background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                if !item.readme.isEmpty {
                    DisclosureGroup("README 摘录") { excerpt(item.readme, height: 240) }
                }
                PaneLine()
                if let local {
                    Text(verbatim: "SHA-256  " + local.sha256)
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    HStack {
                        Button("校验并在访达中显示") {
                            run {
                                let url = try await library.verifiedFile(local)
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }.buttonStyle(.pelorusPrimary)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(local.size), countStyle: .file))
                        Spacer()
                        Button("移除", role: .destructive) { deleting = local }
                    }
                } else {
                    if caution {
                        Toggle("我了解许可仍需核对，仅保存此版本供审阅", isOn: $reviewed).toggleStyle(.checkbox)
                    }
                    HStack {
                        Button("保存源码 ZIP") {
                            run { saved.insert(try await client.download(item, into: library), at: 0) }
                        }.buttonStyle(.pelorusPrimary)
                            .disabled((caution && !reviewed) || address != item.repository || ref != item.revision)
                        Text("仅保存 ZIP，不解压、不安装、不运行。上限 512 MiB。")
                            .font(.callout).foregroundStyle(PelorusTheme.subtle)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
        }
    }

    private func excerpt(_ text: String, height: CGFloat) -> some View {
        ScrollView {
            Text(verbatim: text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }.frame(height: height).background(PelorusTheme.surfaceMuted)
    }

    private func select(_ item: ResourceRevision) {
        current = item
        address = item.repository
        ref = item.revision
        problem = nil
        reviewed = false
    }

    private func inspect(_ repo: String, _ revision: String) {
        address = repo
        ref = revision
        current = nil
        run { select(try await client.inspect(repo, revision: revision)) }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        problem = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
