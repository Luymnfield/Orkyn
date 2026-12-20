import AppKit
import Foundation
import ToolulaCore

/// Drives the Orca `model-usage` (`Luymnfield/orca-model-usage`) plugin host and native UsageSnapshot fallback.
@MainActor
final class ModelUsageBridge: ObservableObject {
    static let shared = ModelUsageBridge()
    static let pluginId = "model-usage"

    enum UsageSubTab: String, CaseIterable, Identifiable {
        case models = "Models"
        case agents = "Agents"
        case limits = "Limits & Links"

        var id: String { rawValue }
    }

    enum ModelSortField: String, CaseIterable {
        case tokens5h
        case tokensToday
        case model
    }

    @Published var snapshot: UsageSnapshot?
    @Published var installedPlugin: OrcaInstalledPlugin?
    @Published var usingPluginWorker = false
    @Published var isScanning = false
    @Published var isInstallingPlugin = false
    @Published var errorMessage: String?

    @Published var activeSubTab: UsageSubTab = .models
    @Published var selectedModelKey: String?
    @Published var sortField: ModelSortField = .tokens5h
    @Published var sortAscending = false

    @Published var refreshIntervalSec: Int = 30
    @Published var includeCacheInTotal: Bool = true
    @Published var hasNodeRuntime: Bool = false

    private var timer: Timer?
    private let manager = OrcaPluginManager(layout: CoreBridge.shared.layout)

    private init() {
        hasNodeRuntime = OrcaWorkerHost.findNodeExecutable() != nil
        reloadPluginMetadata()
    }

    func reloadPluginMetadata() {
        installedPlugin = manager.plugin(id: Self.pluginId)
        let saved = manager.loadSettings(pluginId: Self.pluginId)
        if let sec = saved["refreshIntervalSec"]?.intValue, sec >= 0 {
            refreshIntervalSec = sec
        }
        if let inc = saved["includeCacheInTotal"]?.boolValue {
            includeCacheInTotal = inc
        }
        rescheduleTimer()
    }

    func refresh(force: Bool = false) {
        guard !isScanning else { return }
        isScanning = true
        let plugin = installedPlugin
        let nodeAvailable = hasNodeRuntime
        let mgr = self.manager
        let db = CoreBridge.shared.database
        let botCount = (try? db?.listBotRuns(limit: 500).count) ?? 0
        let fleetCount = (try? db?.listFleetRuns(limit: 500).count) ?? 0
        let fallbackStats = (botCount + fleetCount) > 0
            ? OrcaAggregateStats(totalAgentsSpawned: botCount + fleetCount, totalAgentTimeMs: 0)
            : nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var nextSnapshot: UsageSnapshot?
            var usedWorker = false
            var workerErr: String?

            if let plugin, plugin.enabled, nodeAvailable {
                do {
                    nextSnapshot = try OrcaWorkerHost.fetchUsageSnapshot(
                        plugin: plugin,
                        forceRefresh: force,
                        manager: mgr
                    )
                    usedWorker = true
                } catch {
                    workerErr = error.localizedDescription
                }
            }

            if nextSnapshot == nil {
                nextSnapshot = LocalUsageScanner.scan(
                    options: LocalUsageScanOptions(fallbackOrcaStats: fallbackStats)
                )
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.snapshot = nextSnapshot
                self.usingPluginWorker = usedWorker
                self.errorMessage = workerErr
                self.isScanning = false
            }
        }
    }

    func installOfficialPlugin() {
        guard !isInstallingPlugin else { return }
        isInstallingPlugin = true
        errorMessage = nil
        let mgr = self.manager

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let installed = try mgr.install(
                    source: OrcaPluginManager.defaultModelUsageRepo
                )
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.installedPlugin = installed
                    self.reloadPluginMetadata()
                    self.isInstallingPlugin = false
                    self.refresh(force: true)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.errorMessage = error.localizedDescription
                    self.isInstallingPlugin = false
                }
            }
        }
    }

    func togglePluginEnabled() {
        guard let plugin = installedPlugin else { return }
        try? manager.setEnabled(id: plugin.id, enabled: !plugin.enabled)
        reloadPluginMetadata()
        refresh(force: true)
    }

    func removeInstalledPlugin() {
        try? manager.remove(id: Self.pluginId)
        reloadPluginMetadata()
        refresh(force: true)
    }

    func setRefreshInterval(_ seconds: Int) {
        refreshIntervalSec = max(0, seconds)
        persistSetting(key: "refreshIntervalSec", value: .number(Double(refreshIntervalSec)))
        rescheduleTimer()
    }

    func setIncludeCache(_ include: Bool) {
        includeCacheInTotal = include
        persistSetting(key: "includeCacheInTotal", value: .bool(include))
    }

    private func persistSetting(key: String, value: OrcaJSONValue) {
        var current = manager.loadSettings(pluginId: Self.pluginId)
        current[key] = value
        try? manager.saveSettings(pluginId: Self.pluginId, values: current)
    }

    private func rescheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard refreshIntervalSec > 0 else { return }
        let interval = TimeInterval(refreshIntervalSec)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh(force: false)
            }
        }
    }

    // MARK: - Formatting & Sorting Helpers

    var sortedModels: [ModelUsageEntry] {
        guard let models = snapshot?.models else { return [] }
        let withCache = includeCacheInTotal
        return models.sorted { lhs, rhs in
            let cmp: Bool
            switch sortField {
            case .tokens5h:
                let a = lhs.last5h.tokens.total(includingCache: withCache)
                let b = rhs.last5h.tokens.total(includingCache: withCache)
                cmp = a == b ? lhs.model < rhs.model : a < b
            case .tokensToday:
                let a = lhs.today.tokens.total(includingCache: withCache)
                let b = rhs.today.tokens.total(includingCache: withCache)
                cmp = a == b ? lhs.model < rhs.model : a < b
            case .model:
                cmp = lhs.model.localizedCaseInsensitiveCompare(rhs.model) == .orderedAscending
            }
            return sortAscending ? cmp : !cmp
        }
    }

    static func formatCompact(_ n: Int) -> String {
        if n >= 1_000_000_000 { return String(format: "%.2fB", Double(n) / 1_000_000_000.0) }
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000.0) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000.0) }
        return "\(n)"
    }

    static func formatExact(_ n: Int) -> String {
        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        return fmt.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    static func formatRelative(epochMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(epochMs) / 1000.0)
        let diff = Date().timeIntervalSince(date)
        if abs(diff) < 45 { return diff >= 0 ? "just now" : "in <1m" }
        let mins = Int(abs(diff) / 60)
        if mins < 60 { return diff >= 0 ? "\(mins)m ago" : "in \(mins)m" }
        let hrs = mins / 60
        if hrs < 24 { return diff >= 0 ? "\(hrs)h ago" : "in \(hrs)h" }
        let days = hrs / 24
        return diff >= 0 ? "\(days)d ago" : "in \(days)d"
    }

    static func formatClock(epochMs: Int64) -> String {
        let df = DateFormatter()
        df.dateStyle = .none
        df.timeStyle = .short
        return df.string(from: Date(timeIntervalSince1970: Double(epochMs) / 1000.0))
    }

    static func formatDurationMs(_ ms: Int64) -> String {
        let totalSec = max(0, Int(ms / 1000))
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return "\(totalSec)s"
    }
}
