import SwiftUI
import ToolulaCore

@Observable
final class PluginThemes {
    static let shared = PluginThemes()
    private let defaults: UserDefaults
    private(set) var active: [String: PluginPalette] = [:]

    var accent: OrkynAccent {
        didSet { defaults.set(accent.rawValue, forKey: "orkynAccent") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        accent = OrkynAccent(rawValue: defaults.string(forKey: "orkynAccent") ?? "") ?? .lagoon
    }

    func reload(_ plugins: [OrkynInstalledPlugin]) {
        let ids = Set(defaults.stringArray(forKey: "marketThemes") ?? [])
        let installed = plugins.filter(\.enabled).flatMap { $0.palettes ?? [] }
        var updated: [String: PluginPalette] = [:]
        for palette in installed where ids.contains(palette.id) {
            updated[key(palette)] = palette
        }
        if updated != active { active = updated }
        if ids.count != active.count { persist() }
    }

    private func key(_ palette: PluginPalette) -> String {
        palette.terminal ? "terminal" : palette.mode
    }

    func selected(_ palette: PluginPalette) -> Bool { active[key(palette)]?.id == palette.id }

    func toggle(_ palette: PluginPalette) {
        active[key(palette)] = selected(palette) ? nil : palette
        persist()
    }

    private func persist() {
        defaults.set(active.values.map(\.id), forKey: "marketThemes")
    }

    func adaptive(_ token: String, _ light: UInt32, _ dark: UInt32) -> Color {
        PelorusTheme.adaptive(active["light"]?.colors[token] ?? light, active["dark"]?.colors[token] ?? dark)
    }

    static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}
