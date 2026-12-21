import Foundation
import CryptoKit

public struct MarketPlugin: Decodable, Identifiable, Sendable {
    struct Source: Decodable, Sendable {
        let kind, url: String
        let path: String?
    }
    public struct Release: Decodable, Sendable {
        struct Contribution: Decodable, Sendable { let kind: String }
        public struct Preview: Decodable, Sendable {
            public let label, background, foreground, accent, surface: String
        }
        public let name, version, commit, contentHash, execution: String
        public let license: String?
        public let themePreview: [Preview]?
        let contributes: [Contribution]
    }

    public let id, description: String
    public let categories: [String]
    let source: Source
    private let releases: [Release]
    public var latest: Release? { releases.first }
    public var compatible: Bool {
        guard let r = latest, source.kind == "git",
              source.url == "https://github.com/stablyai/orca-plugins.git",
              source.path?.wholeMatch(of: #/plugins/[a-z0-9-]+/#) != nil,
              id.wholeMatch(of: #/stablyai\.orca-[a-z0-9-]+/#) != nil,
              r.commit.wholeMatch(of: #/[a-f0-9]{40}/#) != nil,
              r.contentHash.wholeMatch(of: #/[a-f0-9]{64}/#) != nil,
              r.execution == "data", !r.contributes.isEmpty else { return false }
        return r.contributes.allSatisfy { ["themes", "terminalThemes"].contains($0.kind) }
    }
}

public struct PluginPalette: Codable, Equatable, Sendable, Identifiable {
    public let id, title, mode: String
    public let terminal: Bool
    public let colors: [String: UInt32]

    public static let ansi = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white",
                              "brightBlack", "brightRed", "brightGreen", "brightYellow", "brightBlue",
                              "brightMagenta", "brightCyan", "brightWhite"]

    public static func rgb(_ hex: String) -> UInt32? {
        guard hex.wholeMatch(of: #/#[A-Fa-f0-9]{6}([A-Fa-f0-9]{2})?/#) != nil else { return nil }
        return UInt32(hex.dropFirst().prefix(6), radix: 16)
    }

    init(plugin: String, entry: OrcaThemeContribution, data: Data, terminal: Bool) throws {
        struct Theme: Decodable {
            let schemaVersion: Int?
            let base, mode: String?
            let tokens, terminal: [String: String]?
        }
        let theme = try JSONDecoder().decode(Theme.self, from: data)
        let required = terminal ? Self.ansi + ["foreground", "background"] : ["--background", "--foreground"]
        guard (theme.schemaVersion ?? 1) == 1, let mode = terminal ? theme.mode : theme.base,
              ["dark", "light"].contains(mode),
              let values = terminal ? theme.terminal : theme.tokens,
              required.allSatisfy({ values[$0].flatMap(Self.rgb) != nil }) else {
            throw OrcaPluginError.invalidManifest("不支持的配色文件 \(entry.path)")
        }
        self.id = plugin + (terminal ? "/terminal/" : "/app/") + entry.id
        self.title = entry.title
        self.terminal = terminal
        self.mode = mode
        self.colors = values.compactMapValues(Self.rgb)
    }
}

public struct OrcaThemeContribution: Codable, Sendable, Equatable {
    public let id, title, path: String
}

public struct PluginMarketplace: Sendable {
    private let fetch: @Sendable (URL, Int) async throws -> Data
    public init() {
        fetch = { url, limit in
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.setValue("Orkyn-Marketplace", forHTTPHeaderField: "User-Agent")
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url?.host == url.host, http.url?.scheme == "https",
                  http.expectedContentLength <= limit else {
                throw OrcaPluginError.installFailed("无法下载 \(url.lastPathComponent)，请稍后重试")
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw OrcaPluginError.installFailed("文件过大") }
                data.append(byte)
            }
            return data
        }
    }

    init(fetch: @escaping @Sendable (URL, Int) async throws -> Data) { self.fetch = fetch }

    private static let raw = "https://raw.githubusercontent.com/stablyai/orca-plugins/"
    public func catalog() async throws -> [MarketPlugin] {
        struct Catalog: Decodable {
            let catalogVersion: Int
            let owner: String
            let plugins: [MarketPlugin]
        }
        let bytes = try await fetch(URL(string: Self.raw + "main/orca-catalog.json")!, 4 << 20)
        let catalog = try JSONDecoder().decode(Catalog.self, from: bytes)
        guard catalog.catalogVersion == 2, catalog.owner == "stablyai",
              Set(catalog.plugins.map(\.id)).count == catalog.plugins.count else {
            throw OrcaPluginError.invalidManifest("无效的 Orca v2 目录")
        }
        return catalog.plugins
    }

    private struct Tree: Decodable {
        struct Entry: Decodable {
            let path, mode, type: String
            let size: Int?
        }
        let tree: [Entry]
        let truncated: Bool
    }

    // Orca tree v1 traverses each directory in UTF-16 order and frames paths and bytes separately.
    static func contentHash(_ files: [String: Data]) -> String {
        var hash = SHA256()
        hash.update(data: Data("orca-plugin-tree-v1\0".utf8))
        let paths = files.keys.sorted { a, b in
            a.split(separator: "/").lexicographicallyPrecedes(b.split(separator: "/")) {
                $0.utf16.lexicographicallyPrecedes($1.utf16)
            }
        }
        for path in paths {
            for block in [Data(path.utf8), files[path]!] {
                withUnsafeBytes(of: UInt64(block.count).bigEndian) { hash.update(bufferPointer: $0) }
                hash.update(data: block)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    public func install(_ plugin: MarketPlugin, manager: OrcaPluginManager = .shared) async throws -> OrcaInstalledPlugin {
        guard plugin.compatible, let release = plugin.latest, let path = plugin.source.path else {
            throw OrcaPluginError.installFailed("仅支持官方数据主题")
        }
        let url = URL(string: "https://api.github.com/repos/stablyai/orca-plugins/git/trees/\(release.commit)?recursive=1")!
        let tree = try JSONDecoder().decode(Tree.self, from: try await fetch(url, 8 << 20))
        let entries = tree.tree.filter { $0.path.hasPrefix(path + "/") }
        guard !tree.truncated, !entries.isEmpty, entries.count <= 2000 else {
            throw OrcaPluginError.installFailed("插件目录不完整或过大")
        }
        var files: [String: Data] = [:]
        var seen = Set<String>()
        var remaining = 50 << 20
        let base = URL(string: Self.raw + release.commit + "/")!
        for entry in entries {
            let relative = String(entry.path.dropFirst(path.count + 1))
            guard relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                $0.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9._ -]*/#) != nil
            }), seen.insert(relative.lowercased()).inserted else {
                throw OrcaPluginError.installFailed("无效或重复的插件路径")
            }
            if entry.type == "tree" && entry.mode == "040000" { continue }
            guard entry.type == "blob", entry.mode == "100644",
                  let size = entry.size, (0...remaining).contains(size) else {
                throw OrcaPluginError.installFailed("不支持的文件类型或大小")
            }
            try Task.checkCancellation()
            let data = try await fetch(base.appendingPathComponent(entry.path), size)
            guard data.count == size else { throw OrcaPluginError.installFailed("文件长度不符") }
            remaining -= size
            files[relative] = data
        }
        guard Self.contentHash(files) == release.contentHash, let json = files["orca-plugin.json"] else {
            throw OrcaPluginError.installFailed("插件内容校验失败")
        }
        var manifest = try JSONDecoder().decode(OrcaPluginManifest.self, from: json)
        guard manifest.manifestVersion == 2, manifest.publisher == "stablyai",
              "stablyai." + manifest.id == plugin.id, manifest.version == release.version,
              manifest.execution == "data", manifest.main == nil, manifest.capabilities?.isEmpty != false,
              let contributes = manifest.contributes, contributes.settings == nil, contributes.panels == nil else {
            throw OrcaPluginError.invalidManifest("插件身份、版本或权限与目录不符")
        }
        manifest.id = plugin.id
        var palettes = [PluginPalette]()
        for (isTerminal, themes) in [(false, contributes.themes), (true, contributes.terminalThemes)] {
            for item in themes ?? [] {
                guard let data = files[item.path] else { throw OrcaPluginError.invalidManifest("缺少主题文件") }
                palettes.append(try PluginPalette(plugin: plugin.id, entry: item, data: data, terminal: isTerminal))
            }
        }
        guard !palettes.isEmpty, Set(palettes.map(\.id)).count == palettes.count else {
            throw OrcaPluginError.invalidManifest("无主题或主题重复")
        }

        let fm = FileManager.default
        try manager.ensureDirectories()
        let staging = manager.pluginsDir.appendingPathComponent(".staging-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        for (name, data) in files {
            let file = staging.appendingPathComponent(name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .withoutOverwriting)
        }
        try Task.checkCancellation()
        return try manager.publish(staging: staging, manifest: manifest, source: base.appendingPathComponent(path).absoluteString,
                                   hash: release.contentHash, palettes: palettes)
    }
}
