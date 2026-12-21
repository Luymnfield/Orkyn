import Foundation
import CryptoKit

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

}

// Retained to decode existing registry entries.
public struct OrkynThemeContribution: Codable, Sendable, Equatable {
    public let id, title, path: String
}

/// Single-file theme SDK. No scripts, URLs, archive extraction or file references.
public struct MarketPlugin: Identifiable, Sendable {
    struct Pack: Codable, Sendable {
        struct Swatch: Codable, Sendable {
            let background, foreground, accent, surface: String
        }
        let format: Int
        let id, name, version, license: String
        let light, dark: Swatch
    }

    private let pack: Pack
    let bytes: Data
    public var id: String { pack.id }
    public var name: String { pack.name }
    public var version: String { pack.version }
    public var license: String { pack.license }
    public var categories: [String] { ["theme", "terminal", "light", "dark", "主题", "终端"] }
    public var contentHash: String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    public let palettes: [PluginPalette]

    init(_ data: Data, builtin: Bool = false) throws {
        let invalid = OrkynPluginError.invalidManifest("Invalid Orkyn theme")
        guard data.count <= 65536,
              let pack = try? JSONDecoder().decode(Pack.self, from: data), pack.format == 1,
              pack.id.wholeMatch(of: #/[a-z][a-z0-9-]{0,40}\.[a-z][a-z0-9-]{0,40}/#) != nil,
              builtin == pack.id.hasPrefix("orkyn."),
              [pack.name, pack.version, pack.license].allSatisfy({
                  !$0.isEmpty && $0.count <= 80 && PromptText.clean($0) == $0 && !$0.contains(where: \.isNewline)
              }) else { throw invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Canonical encoding also discards unknown fields before anything is persisted.
        bytes = try encoder.encode(pack)
        self.pack = pack
        var entries = [PluginPalette]()
        for (mode, swatch) in [("light", pack.light), ("dark", pack.dark)] {
            func color(_ value: String) throws -> UInt32 {
                guard value.count == 7, let rgb = PluginPalette.rgb(value) else { throw invalid }
                return rgb
            }
            let paper = try color(swatch.background), ink = try color(swatch.foreground)
            let tint = try color(swatch.accent), panel = try color(swatch.surface)
            guard paper != ink, panel != ink, tint != paper else { throw invalid }
            let light = mode == "light"
            let name = pack.name + (light ? " Light" : " Dark")
            let tokens = ["--background": paper, "--foreground": ink, "--primary": tint,
                          "--primary-foreground": paper, "--sidebar": panel, "--muted": panel,
                          "--card": paper, "--popover": paper, "--secondary": panel, "--accent": panel]
            entries.append(PluginPalette(id: pack.id + "/app/" + mode, title: name, mode: mode,
                                         terminal: false, colors: tokens))
            let normal: [UInt32] = [0x1C212B,0xBB4744,0x30835F,0x996B23,0x4275BE,0x8B56B3,0x187F87,0xC6CDD9]
            let bright: [UInt32] = [0x656E80,0xFF8384,0x7BDBA9,0xFBD388,0x84BFFF,0xD39BF5,0x75D8DF,0xF8F9FC]
            var terminal = Dictionary(uniqueKeysWithValues: zip(PluginPalette.ansi, normal + bright))
            terminal["background"] = paper
            terminal["foreground"] = ink
            terminal["cursor"] = tint
            entries.append(PluginPalette(id: pack.id + "/terminal/" + mode, title: name, mode: mode,
                                         terminal: true, colors: terminal))
        }
        palettes = entries
    }
}

public struct PluginMarketplace: Sendable {
    public init() {}

    public func catalog() async throws -> [MarketPlugin] {
        let designs = [
            ("Soundings", "F0F6FA 152F45 135D87 E0EBF3", "102335 E1F2FF 82D6FA 183247"),
            ("Juniper", "F3F7F1 20362C 206146 E2EDE3", "14251F E0F3E9 83DFBA 20372D"),
            ("Saffron", "FFF8E9 392A1A 965014 F7ECD3", "2A211A FFF0D7 F7BE69 3C3024"),
            ("Iris", "F7F4FF 302749 6844A3 EDE7F9", "201D30 EDE6FF C3A8FA 302942"),
            ("Clay", "FFF4F0 442A28 9A4032 FBE5DE", "301F20 FFE8E2 FF9985 412D2C"),
            ("Glacier", "EEFAFF 143644 006480 D9EFF9", "0C2330 E3F7FF 6DD9F4 113444"),
            ("Kelp", "F2F6EA 233517 476421 E6ECD9", "1D2816 E6F4DB B2D884 26381D"),
            ("Cobalt", "F1F4FE 16274D 284BBD E2E8FA", "0F1E43 E2E9FF 8CB5FF 182B51"),
            ("Coral", "FFF6F4 42232D 9B2E50 FCE4E4", "321A24 FFE3E6 FF9EAD 412631"),
            ("Fog", "F3F6F7 2A373B 365E63 E5EDEE", "1A2228 E9F1F3 ACCED3 273339"),
            ("Dune", "FAF6EF 372F21 735022 EFE8DB", "28231E F6E6CE E2BE8D 383024"),
            ("Aurora", "F2FBF9 163A38 006A66 DFF4EF", "10252B E3F7F1 71EACE 1B373C"),
            ("Orchid", "FDF5FF 412546 844390 F5E5F8", "2B1D31 F9E4FF E0A3FA 3C2844"),
            ("Tidepool", "EFF8F4 15383A 125867 E2EEE9", "112E30 DEF5EA 81D4D4 1B3B40"),
            ("Ember", "FFF4E8 3D291F 96411E F9E7D1", "30211D FFECDD F6A477 422F27"),
            ("Midnight", "F5F5FF 242C54 484292 E9EAF8", "13162B E8E9FC B7B6FF 212642"),
            ("Graphite", "F7F7F8 242629 405572 E8EAED", "191B1E E9ECF0 B3CBEA 262A2F")
        ]
        func swatch(_ row: String) -> MarketPlugin.Pack.Swatch {
            let colors = row.split(separator: " ").map { "#" + $0 }
            return .init(background: colors[0], foreground: colors[1], accent: colors[2], surface: colors[3])
        }
        return try designs.map { name, light, dark in
            let pack = MarketPlugin.Pack(format: 1, id: "orkyn." + name.lowercased(), name: name,
                                         version: "1.0", license: "Apache-2.0", light: swatch(light), dark: swatch(dark))
            return try MarketPlugin(JSONEncoder().encode(pack), builtin: true)
        }
    }

    public func readTheme(_ url: URL) throws -> MarketPlugin {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw OrkynPluginError.invalidManifest("Expected a local theme file")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try MarketPlugin(file.read(upToCount: 65537) ?? Data())
    }

    @discardableResult
    public func install(_ plugin: MarketPlugin, manager: OrkynPluginManager = .shared) async throws -> OrkynInstalledPlugin {
        let manifest = OrkynPluginManifest(manifestVersion: 1, id: plugin.id, name: plugin.name,
                                          version: plugin.version, license: plugin.license, execution: "data")
        try manager.ensureDirectories()
        let stage = manager.pluginsDir.appendingPathComponent(".theme-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stage) }
        try plugin.bytes.write(to: stage.appendingPathComponent("theme.json"))
        try JSONEncoder().encode(manifest).write(to: stage.appendingPathComponent("orkyn-plugin.json"))
        return try manager.publish(staging: stage, manifest: manifest,
                                   source: plugin.id.hasPrefix("orkyn.") ? "builtin" : "import",
                                   hash: plugin.contentHash, palettes: plugin.palettes)
    }
}
