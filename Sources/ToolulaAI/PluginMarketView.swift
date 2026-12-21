import SwiftUI
import ToolulaCore

struct PluginMarketView: View {
    private enum Filter: String, CaseIterable {
        case available = "可安装", installed = "已安装", all = "全部"
    }
    private let manager = OrkynPluginManager(layout: CoreBridge.shared.layout)
    private let market = PluginMarketplace()
    private let themes = PluginThemes.shared
    @State private var catalog = [MarketPlugin]()
    @State private var installed = [OrkynInstalledPlugin]()
    @State private var filter = Filter.available
    @State private var query = ""
    @State private var selection: String?
    @State private var busy = false
    @State private var error: String?
    @State private var removing: OrkynInstalledPlugin?

    private var ids: [String] {
        let list: [String]
        switch filter {
        case .available: list = catalog.map(\.id)
        case .all: list = catalog.map(\.id) + installed.map(\.id).filter { entry($0) == nil }
        case .installed: list = installed.map(\.id)
        }
        return list.filter { id in
            let tags = entry(id)?.categories.joined(separator: " ") ?? ""
            return query.isEmpty || "\(id) \(name(id)) \(tags)".localizedCaseInsensitiveContains(query)
        }
    }

    private func entry(_ id: String) -> MarketPlugin? { catalog.first { $0.id == id } }
    private func local(_ id: String) -> OrkynInstalledPlugin? { installed.first { $0.id == id } }
    private func name(_ id: String) -> String { entry(id)?.name ?? local(id)?.manifest.name ?? id }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Label("插件市场", systemImage: "puzzlepiece.extension").font(TypeScale.title)
                Spacer()
                Picker("类型", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue.locKey).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 245)
                Button("导入主题…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.json]
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    do {
                        let theme = try market.readTheme(url)
                        catalog.removeAll { $0.id == theme.id }
                        catalog.insert(theme, at: 0)
                        filter = .available
                        query = ""
                        selection = theme.id
                        error = nil
                    } catch { self.error = error.localizedDescription }
                }.disabled(busy)
                Button { Task { await refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }.accessibilityLabel(Text("刷新目录")).help("刷新目录").disabled(busy)
            }.padding()
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    TextField("搜索名称、类别或 ID", text: $query).textFieldStyle(.roundedBorder).padding(12)
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(ids, id: \.self) { id in
                                    marketRow(id).id(id)
                                }
                            }.padding(.horizontal, 10).padding(.bottom, 10)
                        }
                        .onChange(of: selection) { _, value in
                            if let value { proxy.scrollTo(value) }
                        }
                    }
                }.frame(width: 255).background(PelorusTheme.sidebar)
                Divider()
                if let id = selection, ids.contains(id) {
                    ScrollView { detail(id).padding(24).frame(maxWidth: .infinity, alignment: .leading) }
                        .id(id).frame(maxWidth: .infinity)
                } else {
                    ContentUnavailableView(busy ? "正在读取目录…" : "没有匹配的插件", systemImage: "puzzlepiece")
                        .frame(maxWidth: .infinity)
                }
            }
            Divider()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let error {
                    Text(error).foregroundStyle(PelorusTheme.danger).textSelection(.enabled).lineLimit(3)
                } else {
                    Text("Orkyn 离线目录 · \(ids.count) 项")
                    Spacer()
                    Text("市场仅安装数据主题，不执行插件代码")
                }
            }.font(.caption).foregroundStyle(.secondary).padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .frame(minWidth: 720, minHeight: 470)
        .onChange(of: ids, initial: true) { _, visible in
            if !visible.contains(selection ?? "") { selection = visible.first }
        }
        .task { await refresh() }
        .alert("卸载插件？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { plugin in
            Button("取消", role: .cancel) {}
            Button("卸载", role: .destructive) { change { try manager.remove(id: plugin.id) } }
        } message: { plugin in
            Text("移除 \(plugin.manifest.name) 和配色，保留插件设置。")
        }
    }

    private func marketRow(_ id: String) -> some View {
        let selected = selection == id
        let colors = entry(id)?.palettes.first?.colors
        return Button { selection = id } label: {
            HStack(spacing: 10) {
                if let bg = colors?["--background"], let accent = colors?["--primary"] {
                    Image(systemName: "textformat")
                        .foregroundStyle(Color(nsColor: PluginThemes.color(accent)))
                        .frame(width: 30, height: 30)
                        .background(Color(nsColor: PluginThemes.color(bg)), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(PelorusTheme.border))
                } else {
                    Image(systemName: entry(id) != nil ? "terminal" : "puzzlepiece.extension")
                        .frame(width: 30, height: 30)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(name(id)).font(.body.weight(.medium)).lineLimit(1)
                    Text(status(id)).font(.caption).foregroundStyle(PelorusTheme.subtle)
                }
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").font(.caption.bold()) }
            }
            .foregroundStyle(PelorusTheme.ink)
            .padding(9).contentShape(Rectangle())
            .background(selected ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func status(_ id: String) -> LocalizedStringKey {
        if let item = local(id) {
            if let hash = item.contentHash, let next = entry(id), next.contentHash != hash { return "有更新" }
            return item.enabled ? "已安装 · 已启用" : "已安装 · 已停用"
        }
        return "数据主题"
    }

    @ViewBuilder private func detail(_ id: String) -> some View {
        let item = local(id)
        VStack(alignment: .leading, spacing: 16) {
            Text(name(id)).font(TypeScale.display)
            Text(id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            if let release = entry(id) {
                Text([release.version, release.license, String(release.contentHash.prefix(10))]
                    .joined(separator: "   ·   ")).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ForEach(release.palettes.filter { !$0.terminal }) { palette in
                        if let bg = palette.colors["--background"], let fg = palette.colors["--foreground"],
                           let accent = palette.colors["--primary"] {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(palette.title).font(.headline)
                                Text("let sea = \"Orkyn\"").font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(Color(nsColor: PluginThemes.color(accent)))
                            }.foregroundStyle(Color(nsColor: PluginThemes.color(fg)))
                                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: PluginThemes.color(bg)), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                if item == nil || (item?.contentHash != nil && item?.contentHash != release.contentHash) {
                    Button(item == nil ? "安装" : "更新到 \(release.version)") {
                        Task { await install(release) }
                    }.buttonStyle(.pelorusPrimary).disabled(busy)
                }
            }
            if let item {
                Divider()
                HStack {
                    Text("已安装 \(item.manifest.version)").font(.headline)
                    Spacer()
                    if item.contentHash != nil {
                        Button(item.enabled ? "停用" : "启用") {
                            change { try manager.setEnabled(id: id, enabled: !item.enabled) }
                        }
                        Button("卸载", role: .destructive) { removing = item }
                    }
                }.disabled(busy)
                if item.contentHash == nil {
                    Text("手动安装的插件请通过 CLI 或原入口管理。").foregroundStyle(.secondary)
                } else if item.enabled {
                    Text("界面配色随深浅模式生效。终端配色独立设置。").font(.caption).foregroundStyle(.secondary)
                    ForEach(item.palettes ?? []) { palette in
                        HStack {
                            Image(systemName: palette.terminal ? "terminal" : palette.mode == "light" ? "sun.max" : "moon")
                                .frame(width: 20)
                            Text(palette.title)
                            Spacer()
                            Button(themes.selected(palette) ? "恢复默认" : "应用") { themes.toggle(palette) }
                        }.disabled(busy)
                    }
                }
            }
        }
    }

    private func reload() {
        installed = manager.list()
        themes.reload(installed)
        error = nil
    }

    private func change(_ operation: () throws -> Void) {
        do {
            try operation()
            reload()
        } catch { self.error = error.localizedDescription }
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        reload()
        do { catalog = try await market.catalog() }
        catch { self.error = error.localizedDescription }
    }

    private func install(_ plugin: MarketPlugin) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await market.install(plugin, manager: manager)
            reload()
        } catch { self.error = error.localizedDescription }
    }
}
