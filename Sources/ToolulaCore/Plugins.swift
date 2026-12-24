import Foundation

// MARK: - JSON Value Helper

public enum OrkynJSONValue: Codable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: OrkynJSONValue])
    case array([OrkynJSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([OrkynJSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: OrkynJSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 9e15 {
                try container.encode(Int64(n))
            } else {
                try container.encode(n)
            }
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }

    public var intValue: Int? {
        if case .number(let n) = self { return Int(n) }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}

// MARK: - Plugin manifest

public struct OrkynPluginAuthor: Codable, Sendable, Equatable {
    public var name: String
    public var url: String?
}

public struct OrkynPluginPanelContribution: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var icon: String?
    public var entry: String
    public var ui: String?
}

public struct OrkynPluginSettingContribution: Codable, Sendable, Equatable, Identifiable {
    public var id: String { key }
    public var key: String
    public var title: String
    public var description: String?
    public var type: String
    public var `default`: OrkynJSONValue?
    public var `enum`: [OrkynJSONValue]?
    public var enumLabels: [String]?
}

public struct OrkynPluginContributes: Codable, Sendable, Equatable {
    public var themes: [OrkynThemeContribution]?
    public var terminalThemes: [OrkynThemeContribution]?
    public var panels: [OrkynPluginPanelContribution]?
    public var settings: [OrkynPluginSettingContribution]?
}

public struct OrkynPluginCapability: Codable, Sendable, Equatable {
    public var kind: String
}

public struct OrkynPluginManifest: Codable, Sendable, Equatable, Identifiable {
    public var publisher: String?
    public var manifestVersion: Int
    public var id: String
    public var name: String
    public var version: String
    public var description: String?
    public var author: OrkynPluginAuthor?
    public var repository: String?
    public var homepage: String?
    public var license: String?
    public var engines: [String: String]?
    public var execution: String?
    public var pluginApi: Int?
    public var main: String?
    public var contributes: OrkynPluginContributes?
    public var capabilities: [OrkynPluginCapability]?

    public static func load(from directory: URL) throws -> OrkynPluginManifest {
        let native = directory.appendingPathComponent("orkyn-plugin.json")
        let data = try Data(contentsOf: native)
        return try JSONDecoder().decode(OrkynPluginManifest.self, from: data)
    }
}

public struct OrkynInstalledPlugin: Codable, Sendable, Equatable, Identifiable {
    public var id: String { manifest.id }
    public var manifest: OrkynPluginManifest
    public var installPath: String
    public var source: String
    public var enabled: Bool
    public var installedAt: Date
    public var contentHash: String?
    public var palettes: [PluginPalette]?

    public init(
        manifest: OrkynPluginManifest,
        installPath: String,
        source: String,
        enabled: Bool = true,
        installedAt: Date = Date()
    ) {
        self.manifest = manifest
        self.installPath = installPath
        self.source = source
        self.enabled = enabled
        self.installedAt = installedAt
    }
}

// MARK: - UsageSnapshot protocol

public enum UsageAgentKind: String, Codable, Sendable, CaseIterable {
    case claude
    case antigravity
    case gemini
    case codex

    public var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .antigravity: return "Antigravity"
        case .gemini: return "Gemini CLI"
        case .codex: return "Codex"
        }
    }
}

public struct TokenBreakdown: Codable, Sendable, Equatable {
    public var input: Int
    public var output: Int
    public var cacheCreation: Int
    public var cacheRead: Int
    public var directTotal: Int
    public var allTotal: Int

    public init(input: Int = 0, output: Int = 0, cacheCreation: Int = 0, cacheRead: Int = 0) {
        self.input = input
        self.output = output
        self.cacheCreation = cacheCreation
        self.cacheRead = cacheRead
        self.directTotal = input + output
        self.allTotal = input + output + cacheCreation + cacheRead
    }

    public func total(includingCache: Bool) -> Int {
        includingCache ? allTotal : directTotal
    }
}

public struct WindowStats: Codable, Sendable, Equatable {
    public var tokens: TokenBreakdown
    public var requests: Int
    public var sessions: Int

    public init(tokens: TokenBreakdown = TokenBreakdown(), requests: Int = 0, sessions: Int = 0) {
        self.tokens = tokens
        self.requests = requests
        self.sessions = sessions
    }
}

public struct ModelUsageEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { key }
    public var key: String
    public var agent: UsageAgentKind
    public var agentLabel: String
    public var model: String
    public var last5h: WindowStats
    public var today: WindowStats
    public var lastActivityAt: Int64?
}

public struct RateLimitWarning: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(agent.rawValue):\(occurredAt):\(sourceFile ?? "")" }
    public var agent: UsageAgentKind
    public var agentLabel: String
    public var active: Bool
    public var message: String
    public var rateLimitType: String?
    public var occurredAt: Int64
    public var resetsAt: Int64?
    public var sourceFile: String?
}

public struct AgentSourceSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String { agent.rawValue }
    public var agent: UsageAgentKind
    public var label: String
    public var available: Bool
    public var sourceHint: String
    public var last5h: WindowStats
    public var today: WindowStats
    public var totalSessionsSeen: Int
    public var activeSessions: Int
    public var lastActivityAt: Int64?
    public var activeRateLimit: RateLimitWarning?
    public var note: String?
}

public struct QuotaReading: Codable, Sendable, Equatable, Identifiable {
    public var id: String { key }
    public var key: String
    public var label: String
    public var usedPercent: Double
    public var windowMinutes: Int
    public var recordedAt: Int64
    public var resetsAt: Int64?
}

public struct OrkynAggregateStats: Codable, Sendable, Equatable {
    public var totalAgentsSpawned: Int
    public var totalAgentTimeMs: Int64

    public init(totalAgentsSpawned: Int, totalAgentTimeMs: Int64) {
        self.totalAgentsSpawned = totalAgentsSpawned
        self.totalAgentTimeMs = totalAgentTimeMs
    }
}

public struct UsageSnapshotTotals: Codable, Sendable, Equatable {
    public var last5h: WindowStats
    public var today: WindowStats
    public var totalSessionsSeen: Int
    public var activeSessions: Int

    public init(last5h: WindowStats, today: WindowStats, totalSessionsSeen: Int, activeSessions: Int) {
        self.last5h = last5h
        self.today = today
        self.totalSessionsSeen = totalSessionsSeen
        self.activeSessions = activeSessions
    }
}

public struct UsageSnapshot: Codable, Sendable, Equatable {
    public var scannedAt: Int64
    public var scanDurationMs: Int
    public var totals: UsageSnapshotTotals
    public var agents: [AgentSourceSummary]
    public var models: [ModelUsageEntry]
    public var rateLimits: [RateLimitWarning]
    public var quotaReadings: [QuotaReading]
    public var runtimeStats: OrkynAggregateStats?
}

// MARK: - Plugin Manager

public enum OrkynPluginError: LocalizedError {
    case invalidManifest(String)
    case installFailed(String)
    case pluginNotFound(String)
    case workerUnavailable(String)
    case workerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidManifest(let msg): return "Invalid plugin manifest: \(msg)"
        case .installFailed(let msg): return "Plugin installation failed: \(msg)"
        case .pluginNotFound(let id): return "Plugin not found: \(id)"
        case .workerUnavailable(let msg): return "Plugin worker runtime unavailable: \(msg)"
        case .workerFailed(let msg): return "Plugin worker failed: \(msg)"
        }
    }
}

public final class OrkynPluginManager: @unchecked Sendable {
    public static let shared = OrkynPluginManager()

    public let layout: CorePathLayout
    private let fm = FileManager.default
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(layout: CorePathLayout = .default) {
        self.layout = layout
    }

    public var pluginsDir: URL { layout.root.appendingPathComponent("Plugins", isDirectory: true) }
    public var pluginDataDir: URL { layout.root.appendingPathComponent("PluginsData", isDirectory: true) }
    public var registryURL: URL { pluginsDir.appendingPathComponent("registry.json") }

    public func ensureDirectories() throws {
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: pluginDataDir, withIntermediateDirectories: true)
    }

    public func list() -> [OrkynInstalledPlugin] {
        guard let data = try? Data(contentsOf: registryURL),
              let items = try? decoder.decode([OrkynInstalledPlugin].self, from: data) else {
            return discoverDirectFolders()
        }
        // Filter out directories that were manually removed
        return items.filter { fm.fileExists(atPath: $0.installPath) }
    }

    public func plugin(id: String) -> OrkynInstalledPlugin? {
        list().first(where: { $0.id == id })
    }

    private func discoverDirectFolders() -> [OrkynInstalledPlugin] {
        guard let entries = try? fm.contentsOfDirectory(at: pluginsDir, includingPropertiesForKeys: nil) else {
            return []
        }
        var found: [OrkynInstalledPlugin] = []
        for dir in entries where dir.hasDirectoryPath && !dir.lastPathComponent.hasPrefix(".") {
            if let manifest = try? OrkynPluginManifest.load(from: dir) {
                found.append(OrkynInstalledPlugin(
                    manifest: manifest,
                    installPath: dir.path,
                    source: manifest.repository ?? dir.path,
                    enabled: true
                ))
            }
        }
        return found
    }

    private func saveRegistry(_ items: [OrkynInstalledPlugin]) throws {
        try ensureDirectories()
        let data = try encoder.encode(items)
        try data.write(to: registryURL, options: .atomic)
    }

    /// Installs a trusted plugin from `owner/repo`, `https://github.com/...`, or a local folder.
    @discardableResult
    public func install(source: String) throws -> OrkynInstalledPlugin {
        try ensureDirectories()
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OrkynPluginError.installFailed("Empty plugin source")
        }

        let staging = pluginsDir.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }

        let expandedLocal = (trimmed as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: expandedLocal, isDirectory: &isDir), isDir.boolValue {
            let srcURL = URL(fileURLWithPath: expandedLocal, isDirectory: true)
            try fm.copyItem(at: srcURL, to: staging)
        } else {
            let gitURL = normalizeGitURL(trimmed)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            proc.arguments = ["clone", "--depth", "1", "--", gitURL, staging.path]
            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = Pipe()
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw OrkynPluginError.installFailed(errText.isEmpty ? "git clone exited with \(proc.terminationStatus)" : errText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        let manifest: OrkynPluginManifest
        do {
            manifest = try OrkynPluginManifest.load(from: staging)
        } catch {
            throw OrkynPluginError.invalidManifest(error.localizedDescription)
        }
        return try publish(staging: staging, manifest: manifest, source: trimmed)
    }

    private func destination(_ id: String) throws -> URL {
        guard id.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._-]{0,199}/#) != nil,
              id.lowercased() != "registry.json" else {
            throw OrkynPluginError.invalidManifest("Invalid plugin ID")
        }
        return pluginsDir.appendingPathComponent(id, isDirectory: true)
    }

    // Serialize registry changes across the app and CLI. Downloads happen outside this lock.
    private func lockRegistry() throws -> FileHandle {
        try ensureDirectories()
        let fd = open(pluginsDir.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw OrkynPluginError.installFailed("Cannot open registry lock") }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX) == 0 else { throw OrkynPluginError.installFailed("Cannot lock registry") }
        return lock
    }

    func publish(staging: URL, manifest: OrkynPluginManifest, source: String,
                 hash: String? = nil, palettes: [PluginPalette]? = nil) throws -> OrkynInstalledPlugin {
        let dest = try destination(manifest.id)
        let lock = try lockRegistry()
        defer { try? lock.close() }
        var current = list()
        let existing = current.first { $0.id == manifest.id }
        let backup = pluginsDir.appendingPathComponent(".backup-" + UUID().uuidString)
        let replacing = fm.fileExists(atPath: dest.path)
        if replacing {
            guard let existing, existing.installPath == dest.path,
                  hash == nil || existing.contentHash != nil else {
                throw OrkynPluginError.installFailed("该位置已有其他来源的插件")
            }
            try fm.moveItem(at: dest, to: backup)
        }
        var record = OrkynInstalledPlugin(manifest: manifest, installPath: dest.path, source: source,
                                         enabled: existing?.enabled ?? true)
        record.contentHash = hash
        record.palettes = palettes
        current.removeAll { $0.id == record.id }
        current.append(record)
        do {
            try fm.moveItem(at: staging, to: dest)
            do { try saveRegistry(current) } catch {
                try fm.removeItem(at: dest)
                throw error
            }
        } catch {
            if replacing { try fm.moveItem(at: backup, to: dest) }
            throw error
        }
        if replacing { try? fm.removeItem(at: backup) }
        seedDefaultSettings(for: manifest)
        return record
    }

    public func setEnabled(id: String, enabled: Bool) throws {
        let lock = try lockRegistry()
        defer { try? lock.close() }
        var current = list()
        guard let idx = current.firstIndex(where: { $0.id == id }) else {
            throw OrkynPluginError.pluginNotFound(id)
        }
        current[idx].enabled = enabled
        try saveRegistry(current)
    }

    public func remove(id: String) throws {
        let dest = try destination(id)
        let lock = try lockRegistry()
        defer { try? lock.close() }
        let current = list()
        guard current.contains(where: { $0.id == id && $0.installPath == dest.path }) else {
            throw OrkynPluginError.pluginNotFound(id)
        }
        let trash = pluginsDir.appendingPathComponent(".removed-" + UUID().uuidString)
        try fm.moveItem(at: dest, to: trash)
        do { try saveRegistry(current.filter { $0.id != id }) } catch {
            try fm.moveItem(at: trash, to: dest)
            throw error
        }
        try fm.removeItem(at: trash)
    }

    private func normalizeGitURL(_ source: String) -> String {
        if source.contains("://") || source.hasPrefix("git@") {
            return source.hasSuffix(".git") ? source : source + ".git"
        }
        let clean = source.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "https://github.com/\(clean).git"
    }

    // MARK: - Plugin Data & Settings

    public func dataDir(for pluginId: String) -> URL {
        pluginDataDir.appendingPathComponent(pluginId, isDirectory: true)
    }

    public func settingsURL(for pluginId: String) -> URL {
        dataDir(for: pluginId).appendingPathComponent("settings.json")
    }

    public func storageURL(for pluginId: String) -> URL {
        dataDir(for: pluginId).appendingPathComponent("storage.json")
    }

    private func seedDefaultSettings(for manifest: OrkynPluginManifest) {
        let url = settingsURL(for: manifest.id)
        guard !fm.fileExists(atPath: url.path) else { return }
        var defaults: [String: OrkynJSONValue] = [:]
        for item in manifest.contributes?.settings ?? [] {
            if let def = item.default {
                defaults[item.key] = def
            }
        }
        if !defaults.isEmpty {
            try? saveSettings(pluginId: manifest.id, values: defaults)
        }
    }

    public func loadSettings(pluginId: String) -> [String: OrkynJSONValue] {
        guard let data = try? Data(contentsOf: settingsURL(for: pluginId)),
              let dict = try? decoder.decode([String: OrkynJSONValue].self, from: data) else {
            return [:]
        }
        return dict
    }

    public func saveSettings(pluginId: String, values: [String: OrkynJSONValue]) throws {
        try fm.createDirectory(at: dataDir(for: pluginId), withIntermediateDirectories: true)
        let data = try encoder.encode(values)
        try data.write(to: settingsURL(for: pluginId), options: .atomic)
    }

    public func loadStorage(pluginId: String) -> [String: OrkynJSONValue] {
        guard let data = try? Data(contentsOf: storageURL(for: pluginId)),
              let dict = try? decoder.decode([String: OrkynJSONValue].self, from: data) else {
            return [:]
        }
        return dict
    }

    public func saveStorage(pluginId: String, values: [String: OrkynJSONValue]) throws {
        try fm.createDirectory(at: dataDir(for: pluginId), withIntermediateDirectories: true)
        let data = try encoder.encode(values)
        try data.write(to: storageURL(for: pluginId), options: .atomic)
    }
}

// MARK: - Trusted-Worker Host (Node ESM + registerHooks TS Loader)

public enum OrkynWorkerHost {
    /// Locates a suitable Node.js (>= 22.15) executable that supports `module.registerHooks` and TS stripping.
    public static func findNodeExecutable() -> String? {
        let candidates = [
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        proc.arguments = ["node"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus == 0,
           let raw = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        return nil
    }

    /// Invokes a request on an installed `trusted-worker` plugin (one-shot JSON-RPC call over stdio).
    public static func call(
        plugin: OrkynInstalledPlugin,
        method: String,
        input: Data? = nil,
        manager: OrkynPluginManager = .shared
    ) throws -> Data {
        guard plugin.enabled else { throw OrkynPluginError.workerUnavailable("Plugin disabled") }
        let directory = URL(fileURLWithPath: plugin.installPath, isDirectory: true)
        guard let manifest = try? OrkynPluginManifest.load(from: directory), manifest == plugin.manifest else {
            throw OrkynPluginError.invalidManifest("Missing or changed orkyn-plugin.json. Reinstall a trusted Orkyn worker.")
        }
        guard plugin.manifest.execution == "trusted-worker" else {
            throw OrkynPluginError.workerUnavailable("Unsupported execution mode: \(plugin.manifest.execution ?? "none")")
        }
        guard let mainRel = plugin.manifest.main, !mainRel.isEmpty else {
            throw OrkynPluginError.invalidManifest("Missing 'main' worker entrypoint")
        }
        guard let node = findNodeExecutable() else {
            throw OrkynPluginError.workerUnavailable("Node.js runtime not found")
        }

        let mainURL = URL(fileURLWithPath: plugin.installPath, isDirectory: true)
            .appendingPathComponent(mainRel)
        guard FileManager.default.fileExists(atPath: mainURL.path) else {
            throw OrkynPluginError.workerUnavailable("Worker entry not found: \(mainURL.path)")
        }

        try? FileManager.default.createDirectory(at: manager.dataDir(for: plugin.id), withIntermediateDirectories: true)
        let settingsPath = manager.settingsURL(for: plugin.id).path
        let storagePath = manager.storageURL(for: plugin.id).path
        let inputJSON = input.flatMap { String(data: $0, encoding: .utf8) } ?? "undefined"

        let script = """
        import * as fs from 'node:fs';
        import * as path from 'node:path';
        import { registerHooks, stripTypeScriptTypes } from 'node:module';
        import { fileURLToPath, pathToFileURL } from 'node:url';

        if (typeof registerHooks !== 'function' || typeof stripTypeScriptTypes !== 'function') {
          console.error('Node.js with registerHooks & stripTypeScriptTypes is required');
          process.exit(42);
        }

        const pluginEntry = process.env.PELORUS_PLUGIN_ENTRY;
        const pluginMethod = process.env.PELORUS_PLUGIN_METHOD;
        const settingsFile = process.env.PELORUS_PLUGIN_SETTINGS;
        const storageFile = process.env.PELORUS_PLUGIN_STORAGE;
        const rawInput = process.env.PELORUS_PLUGIN_INPUT;

        function readJsonFile(p, fallback) {
          try { return JSON.parse(fs.readFileSync(p, 'utf8')); } catch { return fallback; }
        }
        function writeJsonFile(p, obj) {
          fs.mkdirSync(path.dirname(p), { recursive: true });
          fs.writeFileSync(p, JSON.stringify(obj, null, 2), 'utf8');
        }

        registerHooks({
          resolve(specifier, context, nextResolve) {
            if (specifier === 'orkyn/worker') {
              return { url: 'orkyn-virtual:///worker', shortCircuit: true };
            }
            if ((specifier.startsWith('./') || specifier.startsWith('../')) && !path.extname(specifier)) {
              const parentDir = context.parentURL && context.parentURL.startsWith('file://')
                ? path.dirname(fileURLToPath(context.parentURL))
                : path.dirname(pluginEntry);
              for (const ext of ['.ts', '.tsx', '.mts', '.js', '.mjs']) {
                const candidate = path.resolve(parentDir, specifier + ext);
                if (fs.existsSync(candidate)) {
                  return { url: pathToFileURL(candidate).href, shortCircuit: true };
                }
              }
            }
            return nextResolve(specifier, context);
          },
          load(url, context, nextLoad) {
            if (url === 'orkyn-virtual:///worker') {
              return { format: 'module', source: 'export default {};', shortCircuit: true };
            }
            if (url.startsWith('file://') && (/\\.tsx?$/i.test(url) || /\\.mts$/i.test(url))) {
              const filePath = fileURLToPath(url);
              const raw = fs.readFileSync(filePath, 'utf8');
              const stripped = stripTypeScriptTypes(raw, { mode: 'strip', sourceUrl: url });
              return { format: 'module', source: stripped, shortCircuit: true };
            }
            return nextLoad(url, context);
          }
        });

        const handlers = new Map();
        let currentStorage = readJsonFile(storageFile, {});
        const currentSettings = readJsonFile(settingsFile, {});

        const host = {
          log: (...args) => console.error('[plugin]', ...args),
          storage: {
            async get(key) { return currentStorage[key] ?? null; },
            async set(key, value) {
              currentStorage[key] = value;
              writeJsonFile(storageFile, currentStorage);
            },
            async delete(key) {
              delete currentStorage[key];
              writeJsonFile(storageFile, currentStorage);
            }
          },
          settings: {
            async get(key) { return currentSettings[key]; },
            async getAll() { return { ...currentSettings }; },
            onChange() { return () => {}; }
          },
          panels: {
            handle(name, fn) { handlers.set(name, fn); },
            post(_event, _payload) {}
          }
        };

        const mod = await import(pathToFileURL(pluginEntry).href);
        const activate = mod.default?.default ?? mod.default ?? mod.activate;
        if (typeof activate !== 'function') {
          throw new Error('Plugin entrypoint does not export activate function');
        }
        await activate(host);

        const handler = handlers.get(pluginMethod);
        if (typeof handler !== 'function') {
          throw new Error(`No handler registered for method: ${pluginMethod}`);
        }
        const parsedInput = rawInput === 'undefined' ? undefined : JSON.parse(rawInput);
        const controller = new AbortController();
        const result = await handler(parsedInput, { signal: controller.signal });
        process.stdout.write(JSON.stringify({ ok: true, result }) + '\\n');
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: node)
        proc.arguments = ["--input-type=module", "--no-warnings", "-e", script]
        var env = ProcessInfo.processInfo.environment
        env["PELORUS_PLUGIN_ENTRY"] = mainURL.path
        env["PELORUS_PLUGIN_METHOD"] = method
        env["PELORUS_PLUGIN_SETTINGS"] = settingsPath
        env["PELORUS_PLUGIN_STORAGE"] = storagePath
        env["PELORUS_PLUGIN_INPUT"] = inputJSON
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard proc.terminationStatus == 0 else {
            throw OrkynPluginError.workerFailed(errText.isEmpty ? "Worker exited with status \(proc.terminationStatus)" : errText)
        }

        guard let obj = try? JSONSerialization.jsonObject(with: outData) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              let resultObj = obj["result"],
              JSONSerialization.isValidJSONObject(resultObj) else {
            throw OrkynPluginError.workerFailed("Malformed worker JSON output")
        }
        return try JSONSerialization.data(withJSONObject: resultObj)
    }

    public static func fetchUsageSnapshot(
        plugin: OrkynInstalledPlugin,
        forceRefresh: Bool,
        manager: OrkynPluginManager = .shared
    ) throws -> UsageSnapshot {
        let method = forceRefresh ? "usage.refresh" : "usage.get"
        let input = forceRefresh ? nil : Data(#"{"maxAgeMs":10000}"#.utf8)
        let resultData = try call(plugin: plugin, method: method, input: input, manager: manager)
        return try JSONDecoder().decode(UsageSnapshot.self, from: resultData)
    }
}

// MARK: - Native Local Usage Scanner (Zero-Dependency Compatible Fallback)

public struct LocalUsageScanOptions: Sendable {
    public var homeDirectory: URL
    public var claudeStatusFile: URL
    public var codexHomeDirectory: URL
    public var nowMs: Int64
    public var runtimeStats: OrkynAggregateStats?

    public init(
        homeDirectory: URL = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser,
        claudeStatusFile: URL? = nil,
        codexHomeDirectory: URL? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        runtimeStats: OrkynAggregateStats? = nil
    ) {
        self.homeDirectory = homeDirectory
        let local = CorePathLayout.default.root.deletingLastPathComponent().path == homeDirectory.path
        self.claudeStatusFile = claudeStatusFile ?? (local ? CorePathLayout.default.cache : homeDirectory)
            .appendingPathComponent("claude-status.json")
        if let codexHomeDirectory {
            self.codexHomeDirectory = codexHomeDirectory
        } else if local, let selected = try? BotProfiles().home() {
            self.codexHomeDirectory = selected
        } else if local, ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"] == nil, let envCodex = ProcessInfo.processInfo.environment["CODEX_HOME"], !envCodex.isEmpty {
            self.codexHomeDirectory = URL(fileURLWithPath: envCodex, isDirectory: true)
        } else {
            self.codexHomeDirectory = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        }
        self.nowMs = nowMs
        self.runtimeStats = runtimeStats
    }
}

public enum LocalUsageScanner {
    static let fiveHoursMs: Int64 = 5 * 60 * 60 * 1000
    private static let maxWalkDepth = 6

    struct RawRecord {
        let dedupeKey: String
        let agent: UsageAgentKind
        let model: String
        let sessionId: String
        let timestampMs: Int64
        let input: Int
        let output: Int
        let cacheCreation: Int
        let cacheRead: Int
        var project: String?

        var total: Int { input + output + cacheCreation + cacheRead }
    }

    private struct MutableTokens {
        var input = 0
        var output = 0
        var cacheCreation = 0
        var cacheRead = 0

        mutating func add(_ r: RawRecord) {
            input += r.input
            output += r.output
            cacheCreation += r.cacheCreation
            cacheRead += r.cacheRead
        }

        var breakdown: TokenBreakdown {
            TokenBreakdown(input: input, output: output, cacheCreation: cacheCreation, cacheRead: cacheRead)
        }
    }

    private struct MutableWindow {
        var tokens = MutableTokens()
        var requests = 0
        var sessions = Set<String>()

        mutating func add(_ r: RawRecord) {
            tokens.add(r)
            requests += 1
            sessions.insert(r.sessionId)
        }

        var stats: WindowStats {
            WindowStats(tokens: tokens.breakdown, requests: requests, sessions: sessions.count)
        }
    }

    public static func scan(options: LocalUsageScanOptions = LocalUsageScanOptions()) -> UsageSnapshot {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let nowMs = options.nowMs
        let fiveHoursAgoMs = nowMs - fiveHoursMs
        let startOfDayDate = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(nowMs) / 1000.0))
        let todayStartMs = Int64(startOfDayDate.timeIntervalSince1970 * 1000)
        let earliestCutoffMs = min(fiveHoursAgoMs, todayStartMs)

        var allRateLimits: [RateLimitWarning] = []
        var claudeRecordsByDedupe: [String: RawRecord] = [:]
        var latestClaudeSuccessAt: Int64 = 0

        // 1. Claude Code
        let claudeProjects = options.homeDirectory.appendingPathComponent(".claude/projects", isDirectory: true)
        let claudeSessions = options.homeDirectory.appendingPathComponent(".claude/sessions", isDirectory: true)
        let claudeAvailable = isDirectory(claudeProjects)
        let claudeFiles = claudeAvailable ? collectFiles(under: claudeProjects, where: { $0.pathExtension == "jsonl" }) : []
        let claudeActiveSessions = countActiveClaudeSessions(in: claudeSessions)

        for (file, mtimeMs) in claudeFiles where mtimeMs >= earliestCutoffMs {
            let parsed = UsageFiles.shared.read(file, mtimeMs) { parseClaudeFile(file, fallbackMtimeMs: mtimeMs, nowMs: nowMs) }
            for rec in parsed.records {
                claudeRecordsByDedupe[rec.dedupeKey] = rec
                if rec.timestampMs > latestClaudeSuccessAt { latestClaudeSuccessAt = rec.timestampMs }
            }
            allRateLimits.append(contentsOf: parsed.rateLimits)
        }

        for idx in allRateLimits.indices {
            let limit = allRateLimits[idx]
            allRateLimits[idx].active = limit.resetsAt.map { $0 > nowMs } ?? (nowMs - limit.occurredAt < fiveHoursMs && latestClaudeSuccessAt <= limit.occurredAt)
        }

        // 2. Antigravity
        let agyGeminiDir = options.homeDirectory.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
        let agyAvailable = isDirectory(agyGeminiDir)
        var agyFiles: [(URL, Int64)] = []
        if isDirectory(agyGeminiDir) {
            agyFiles.append(contentsOf: collectFiles(under: agyGeminiDir, where: { $0.lastPathComponent == "transcript.jsonl" }))
        }
        var agyRecords: [RawRecord] = []
        for (file, mtimeMs) in agyFiles where mtimeMs >= earliestCutoffMs {
            let parsed = UsageFiles.shared.read(file, mtimeMs) { parseAntigravityTranscript(file, fallbackMtimeMs: mtimeMs, nowMs: nowMs) }
            agyRecords.append(contentsOf: parsed.records)
            allRateLimits.append(contentsOf: parsed.rateLimits)
        }

        // 3. Gemini CLI
        let geminiTmpDir = options.homeDirectory.appendingPathComponent(".gemini/tmp", isDirectory: true)
        let geminiSessionsDir = options.homeDirectory.appendingPathComponent(".gemini/sessions", isDirectory: true)
        var geminiFiles: [(URL, Int64)] = []
        if isDirectory(geminiTmpDir) {
            geminiFiles.append(contentsOf: collectFiles(under: geminiTmpDir, where: {
                $0.pathExtension == "json" && $0.path.contains("/chats/")
            }))
        }
        if isDirectory(geminiSessionsDir) {
            geminiFiles.append(contentsOf: collectFiles(under: geminiSessionsDir, where: { $0.pathExtension == "json" }))
        }
        let geminiAvailable = !geminiFiles.isEmpty
        var geminiRecords: [RawRecord] = []
        for (file, mtimeMs) in geminiFiles where mtimeMs >= earliestCutoffMs {
            geminiRecords.append(contentsOf: UsageFiles.shared.read(file, mtimeMs) { (parseGeminiChatFile(file, fallbackMtimeMs: mtimeMs), []) }.records)
        }

        // 4. Codex CLI
        let (codexDirs, codexFiles) = codexSessionFiles(options)
        let codexAvailable = !codexFiles.isEmpty || !codexDirs.isEmpty
        var codexRecords: [RawRecord] = []
        for (file, mtimeMs) in codexFiles where mtimeMs >= earliestCutoffMs {
            let parsed = UsageFiles.shared.read(file, mtimeMs) { parseCodexFile(file, fallbackMtimeMs: mtimeMs, nowMs: nowMs) }
            codexRecords.append(contentsOf: parsed.records)
            allRateLimits.append(contentsOf: parsed.rateLimits)
        }

        let allRecords: [RawRecord] =
            Array(claudeRecordsByDedupe.values) + agyRecords + geminiRecords + codexRecords

        // Aggregate per agent and per model
        var agent5h: [UsageAgentKind: MutableWindow] = [:]
        var agentToday: [UsageAgentKind: MutableWindow] = [:]
        var agentLastActivity: [UsageAgentKind: Int64] = [:]
        var model5h: [String: MutableWindow] = [:]
        var modelToday: [String: MutableWindow] = [:]
        var modelLastActivity: [String: Int64] = [:]
        var modelMeta: [String: (UsageAgentKind, String)] = [:]
        var total5h = MutableWindow()
        var totalToday = MutableWindow()

        for rec in allRecords {
            if let prev = agentLastActivity[rec.agent] {
                if rec.timestampMs > prev { agentLastActivity[rec.agent] = rec.timestampMs }
            } else {
                agentLastActivity[rec.agent] = rec.timestampMs
            }

            let mKey = "\(rec.agent.rawValue):\(rec.model)"
            modelMeta[mKey] = (rec.agent, rec.model)
            if let prevM = modelLastActivity[mKey] {
                if rec.timestampMs > prevM { modelLastActivity[mKey] = rec.timestampMs }
            } else {
                modelLastActivity[mKey] = rec.timestampMs
            }

            if rec.timestampMs >= fiveHoursAgoMs {
                agent5h[rec.agent, default: MutableWindow()].add(rec)
                model5h[mKey, default: MutableWindow()].add(rec)
                total5h.add(rec)
            }
            if rec.timestampMs >= todayStartMs {
                agentToday[rec.agent, default: MutableWindow()].add(rec)
                modelToday[mKey, default: MutableWindow()].add(rec)
                totalToday.add(rec)
            }
        }

        // A limit read earlier from an unchanged file may have run out since.
        for idx in allRateLimits.indices where allRateLimits[idx].agent != .claude {
            allRateLimits[idx].active = nowMs - allRateLimits[idx].occurredAt < fiveHoursMs
        }

        let quotaReadings = mergedQuota(options, codexFiles: codexFiles)
        let runtimeStats = options.runtimeStats

        let sortedLimits = allRateLimits.sorted { $0.occurredAt > $1.occurredAt }
        let fileCounts: [UsageAgentKind: Int] = [
            .claude: claudeFiles.count,
            .antigravity: agyFiles.count,
            .gemini: geminiFiles.count,
            .codex: codexFiles.count
        ]
        let availMap: [UsageAgentKind: Bool] = [
            .claude: claudeAvailable,
            .antigravity: agyAvailable,
            .gemini: geminiAvailable,
            .codex: codexAvailable
        ]
        let hintMap: [UsageAgentKind: String] = [
            .claude: "~/.claude/projects",
            .antigravity: "~/.gemini/antigravity/brain",
            .gemini: "~/.gemini/tmp",
            .codex: options.codexHomeDirectory.appendingPathComponent("sessions").path
        ]

        let agents: [AgentSourceSummary] = UsageAgentKind.allCases.map { kind in
            let avail = availMap[kind] ?? false
            let activeRate = sortedLimits.first(where: { $0.agent == kind && $0.active })
            let activeCount = kind == .claude ? claudeActiveSessions : 0
            let filesCount = fileCounts[kind] ?? 0
            let note: String? = avail
                ? "\(filesCount) log file\(filesCount == 1 ? "" : "s") detected"
                : "Local logs directory not found"
            return AgentSourceSummary(
                agent: kind,
                label: kind.displayName,
                available: avail,
                sourceHint: hintMap[kind] ?? "",
                last5h: (agent5h[kind] ?? MutableWindow()).stats,
                today: (agentToday[kind] ?? MutableWindow()).stats,
                totalSessionsSeen: (agentToday[kind] ?? MutableWindow()).sessions.union((agent5h[kind] ?? MutableWindow()).sessions).count,
                activeSessions: activeCount,
                lastActivityAt: agentLastActivity[kind],
                activeRateLimit: activeRate,
                note: note
            )
        }

        let models: [ModelUsageEntry] = modelMeta.compactMap { (key, meta) in
            let s5 = (model5h[key] ?? MutableWindow()).stats
            let sToday = (modelToday[key] ?? MutableWindow()).stats
            guard s5.requests > 0 || sToday.requests > 0 else { return nil }
            return ModelUsageEntry(
                key: key,
                agent: meta.0,
                agentLabel: meta.0.displayName,
                model: meta.1,
                last5h: s5,
                today: sToday,
                lastActivityAt: modelLastActivity[key]
            )
        }.sorted {
            if $0.last5h.tokens.allTotal != $1.last5h.tokens.allTotal {
                return $0.last5h.tokens.allTotal > $1.last5h.tokens.allTotal
            }
            return $0.today.tokens.allTotal > $1.today.tokens.allTotal
        }

        let seenAll = totalToday.sessions.union(total5h.sessions).count
        let durationMs = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)

        return UsageSnapshot(
            scannedAt: nowMs,
            scanDurationMs: max(1, durationMs),
            totals: UsageSnapshotTotals(
                last5h: total5h.stats,
                today: totalToday.stats,
                totalSessionsSeen: seenAll,
                activeSessions: claudeActiveSessions
            ),
            agents: agents,
            models: models,
            rateLimits: sortedLimits,
            quotaReadings: quotaReadings,
            runtimeStats: runtimeStats
        )
    }

    // MARK: - File Parsers

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func collectFiles(under root: URL, where predicate: (URL) -> Bool) -> [(URL, Int64)] {
        let fm = FileManager.default
        var results: [(URL, Int64)] = []
        var stack: [(URL, Int)] = [(root, 0)]
        while let (dir, depth) = stack.popLast() {
            if depth > maxWalkDepth { continue }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey],
                options: []
            ) else { continue }
            for item in items {
                let name = item.lastPathComponent
                if name == ".git" || name == "node_modules" { continue }
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey])
                if vals?.isDirectory == true {
                    stack.append((item, depth + 1))
                } else if vals?.isRegularFile == true, predicate(item) {
                    let mtime = Int64((vals?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
                    results.append((item, mtime))
                }
            }
        }
        return results
    }

    private static func countActiveClaudeSessions(in dir: URL) -> Int {
        guard isDirectory(dir),
              let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return 0
        }
        var count = 0
        for item in items where item.pathExtension == "json" {
            guard let data = try? Data(contentsOf: item),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = toInt(obj["pid"]), pid > 0 else { continue }
            if Darwin.kill(pid_t(pid), 0) == 0 || errno == EPERM {
                count += 1
            }
        }
        return count
    }

    /// Calls back for the lines that contain one of the words. Most lines of a log are skipped without a copy.
    private static func forEachLine(in url: URL, containing words: [String], _ body: (Data, Int) -> Void) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        let words = words.map { Array($0.utf8) }
        data.withUnsafeBytes { raw in
            guard var line = raw.baseAddress else { return }
            let end = line + raw.count
            var number = 0
            while line < end {
                let stop = memchr(line, 0x0A, end - line).map { UnsafeRawPointer($0) } ?? end
                let length = stop - line
                if length > 0 {
                    number += 1
                    if words.contains(where: { memmem(line, length, $0, $0.count) != nil }) {
                        autoreleasepool { body(Data(bytes: line, count: length), number) }
                    }
                }
                line = stop + 1
            }
        }
    }

    static func parseClaudeFile(_ url: URL, fallbackMtimeMs: Int64, nowMs: Int64) -> (records: [RawRecord], rateLimits: [RateLimitWarning]) {
        var byDedupe: [String: RawRecord] = [:]
        var limits: [RateLimitWarning] = []
        let fallbackSession = url.deletingPathExtension().lastPathComponent

        forEachLine(in: url, containing: ["\"assistant\"", "rate_limit", "usage_limit_reached"]) { data, lineIdx in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            let ts = toEpochMs(obj["timestamp"]) ?? fallbackMtimeMs
            let sessionId = (obj["sessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackSession
            let msg = obj["message"] as? [String: Any]
            let msgText = extractText(msg?["content"])

            let isRateLimit = (obj["error"] as? String) == "rate_limit"
                || (obj["apiError"] as? String) == "usage_limit_reached"
                || (obj["apiErrorType"] as? String) == "rate_limit_error"
                || ((obj["isApiErrorMessage"] as? Bool) == true && msgText.range(of: "limit", options: .caseInsensitive) != nil)

            if isRateLimit {
                let apiInfo = (obj["apiErrorParams"] as? [String: Any])?["rate_limit_info"] as? [String: Any]
                let quota = obj["quotaLimits"] as? [String: Any]
                let resetsAt = toEpochMs(apiInfo?["resetsAt"]) ?? toEpochMs(quota?["resetsAt"])
                let rateType = (apiInfo?["rateLimitType"] as? String) ?? (quota?["rateLimitType"] as? String)
                limits.append(RateLimitWarning(
                    agent: .claude,
                    agentLabel: UsageAgentKind.claude.displayName,
                    active: resetsAt.map { $0 > nowMs } ?? ((nowMs - ts) < fiveHoursMs),
                    message: msgText.isEmpty ? "Claude Code rate limit reached" : msgText,
                    rateLimitType: rateType,
                    occurredAt: ts,
                    resetsAt: resetsAt,
                    sourceFile: url.path
                ))
                return
            }

            guard (obj["type"] as? String) == "assistant", let msg,
                  let rawModel = msg["model"] as? String else { return }
            let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if model.isEmpty || model == "<synthetic>" { return }
            guard let usage = msg["usage"] as? [String: Any] else { return }

            let input = toInt(usage["input_tokens"]) ?? 0
            let output = toInt(usage["output_tokens"]) ?? 0
            let cacheCreate = toInt(usage["cache_creation_input_tokens"]) ?? 0
            let cacheRead = toInt(usage["cache_read_input_tokens"]) ?? 0
            if input + output + cacheCreate + cacheRead == 0 { return }

            let msgId = (msg["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let reqId = (obj["requestId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let dedupeKey = msgId ?? reqId ?? "\(url.path):\(lineIdx)"

            byDedupe[dedupeKey] = RawRecord(
                dedupeKey: dedupeKey,
                agent: .claude,
                model: model,
                sessionId: sessionId,
                timestampMs: ts,
                input: input,
                output: output,
                cacheCreation: cacheCreate,
                cacheRead: cacheRead,
                project: obj["cwd"] as? String
            )
        }
        return (Array(byDedupe.values), limits)
    }

    static func parseAntigravityTranscript(_ url: URL, fallbackMtimeMs: Int64, nowMs: Int64) -> (records: [RawRecord], rateLimits: [RateLimitWarning]) {
        var byStep: [String: RawRecord] = [:]
        var limits: [RateLimitWarning] = []
        let brainConvDir = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sessionId = brainConvDir.lastPathComponent.isEmpty ? url.path : brainConvDir.lastPathComponent

        forEachLine(in: url, containing: ["PLANNER_RESPONSE", "rate_limit"]) { data, lineIdx in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let ts = toEpochMs(obj["created_at"] ?? obj["timestamp"]) ?? fallbackMtimeMs
            guard (obj["type"] as? String) == "PLANNER_RESPONSE",
                  let rawModel = obj["model"] as? String else { return }
            let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if model.isEmpty { return }

            let input = toInt(obj["input_tokens"]) ?? 0
            let output = toInt(obj["output_tokens"]) ?? 0
            let cacheRead = toInt(obj["cache_read_tokens"]) ?? 0
            if input + output + cacheRead == 0 { return }

            let stepKey: String = {
                if let step = toInt(obj["step_index"]) { return "\(url.path):step:\(step)" }
                return "\(url.path):line:\(lineIdx)"
            }()

            byStep[stepKey] = RawRecord(
                dedupeKey: stepKey,
                agent: .antigravity,
                model: model,
                sessionId: sessionId,
                timestampMs: ts,
                input: input,
                output: output,
                cacheCreation: 0,
                cacheRead: cacheRead
            )

            if let status = obj["status"] as? String,
               status.range(of: "rate_limit|quota", options: [.regularExpression, .caseInsensitive]) != nil,
               nowMs - ts < fiveHoursMs {
                limits.append(RateLimitWarning(
                    agent: .antigravity,
                    agentLabel: UsageAgentKind.antigravity.displayName,
                    active: true,
                    message: "Antigravity reported \(status)",
                    rateLimitType: nil,
                    occurredAt: ts,
                    resetsAt: nil,
                    sourceFile: url.path
                ))
            }
        }
        return (Array(byStep.values), limits)
    }

    static func parseGeminiChatFile(_ url: URL, fallbackMtimeMs: Int64) -> [RawRecord] {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let sessionId = (root["sessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent
        let fallbackTs = toEpochMs(root["lastUpdated"] ?? root["startTime"]) ?? fallbackMtimeMs
        let messages = root["messages"] as? [[String: Any]] ?? []
        var records: [RawRecord] = []
        for (idx, msg) in messages.enumerated() {
            guard let tokens = msg["tokens"] as? [String: Any] else { continue }
            let model = (msg["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "gemini"
            let input = toInt(tokens["input"]) ?? 0
            let output = (toInt(tokens["output"]) ?? 0) + (toInt(tokens["thoughts"]) ?? 0)
            let cacheRead = toInt(tokens["cached"]) ?? 0
            if input + output + cacheRead == 0 { continue }
            let msgId = (msg["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(idx)"
            records.append(RawRecord(
                dedupeKey: "\(url.path):\(msgId)",
                agent: .gemini,
                model: model,
                sessionId: sessionId,
                timestampMs: toEpochMs(msg["timestamp"]) ?? fallbackTs,
                input: input,
                output: output,
                cacheCreation: 0,
                cacheRead: cacheRead
            ))
        }
        return records
    }

    static func parseCodexFile(_ url: URL, fallbackMtimeMs: Int64, nowMs: Int64) -> (records: [RawRecord], rateLimits: [RateLimitWarning]) {
        var records: [RawRecord] = []
        var limits: [RateLimitWarning] = []
        var sessionId = url.deletingPathExtension().lastPathComponent
        var currentModel = "codex"
        var prevIn = 0
        var prevCached = 0
        var prevOut = 0
        var project: String?
        var previousTotal: NSDictionary?

        // Every limit message has "limit" in it, in upper or lower case.
        forEachLine(in: url, containing: ["\"session_meta\"", "\"turn_context\"", "\"token_count\"", "limit", "Limit", "LIMIT"]) { data, lineIdx in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let ts = toEpochMs(obj["timestamp"]) ?? fallbackMtimeMs
            let payload = obj["payload"] as? [String: Any]
            let type = obj["type"] as? String

            if type == "session_meta", let sid = payload?["id"] as? String, !sid.isEmpty {
                sessionId = sid
                project = payload?["cwd"] as? String
                return
            }
            if type == "turn_context", let model = payload?["model"] as? String, !model.isEmpty {
                currentModel = model
                project = payload?["cwd"] as? String ?? project
                return
            }

            if type == "event_msg", (payload?["type"] as? String) == "token_count" {
                let info = payload?["info"] as? [String: Any]
                let lastUsage = info?["last_token_usage"] as? [String: Any]
                let totalUsage = info?["total_token_usage"] as? [String: Any]

                // Codex reports the same numbers again when only the quota changed.
                if let totalUsage {
                    let total = totalUsage as NSDictionary
                    if total == previousTotal { return }
                    previousTotal = total
                }

                var input = 0
                var cacheRead = 0
                var output = 0
                if let lastUsage {
                    input = toInt(lastUsage["input_tokens"]) ?? 0
                    cacheRead = toInt(lastUsage["cached_input_tokens"]) ?? 0
                    output = toInt(lastUsage["output_tokens"]) ?? 0
                } else if let totalUsage {
                    let tIn = toInt(totalUsage["input_tokens"]) ?? 0
                    let tCached = toInt(totalUsage["cached_input_tokens"]) ?? 0
                    let tOut = toInt(totalUsage["output_tokens"]) ?? 0
                    input = max(0, tIn - prevIn)
                    cacheRead = max(0, tCached - prevCached)
                    output = max(0, tOut - prevOut)
                    prevIn = tIn; prevCached = tCached; prevOut = tOut
                }
                // Codex counts cached tokens as part of the input, and reasoning as part of the output.
                cacheRead = min(cacheRead, input)
                input -= cacheRead

                let model = (info?["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? currentModel
                if input + cacheRead + output > 0 {
                    records.append(RawRecord(
                        dedupeKey: "\(url.path):\(lineIdx)",
                        agent: .codex,
                        model: model,
                        sessionId: sessionId,
                        timestampMs: ts,
                        input: input,
                        output: output,
                        cacheCreation: 0,
                        cacheRead: cacheRead,
                        project: project
                    ))
                }
                return
            }

            if let payload,
               let pType = payload["type"] as? String,
               (pType == "error" || pType == "rate_limit"),
               let msg = payload["message"] as? String,
               msg.range(of: "rate[- ]?limit|usage limit", options: [.regularExpression, .caseInsensitive]) != nil {
                limits.append(RateLimitWarning(
                    agent: .codex,
                    agentLabel: UsageAgentKind.codex.displayName,
                    active: (nowMs - ts) < fiveHoursMs,
                    message: msg,
                    rateLimitType: nil,
                    occurredAt: ts,
                    resetsAt: toEpochMs(payload["resets_at"] ?? payload["resetsAt"]),
                    sourceFile: url.path
                ))
            }
        }
        return (records, limits)
    }

    static func codexSessionFiles(_ options: LocalUsageScanOptions) -> ([URL], [(URL, Int64)]) {
        let dirs = [
            options.codexHomeDirectory.appendingPathComponent("sessions", isDirectory: true),
        ].filter { isDirectory($0) }
        var seen = Set<String>()
        var files: [(URL, Int64)] = []
        for dir in dirs where seen.insert(dir.standardizedFileURL.path).inserted {
            files.append(contentsOf: collectFiles(under: dir, where: { $0.pathExtension == "jsonl" }))
        }
        return (dirs, files)
    }

    private static func mergedQuota(_ options: LocalUsageScanOptions, codexFiles: [(URL, Int64)]) -> [QuotaReading] {
        let cached = (try? Data(contentsOf: options.claudeStatusFile))
            .flatMap { try? JSONDecoder().decode([QuotaReading].self, from: $0) } ?? []
        let claude = cached.filter { $0.key.hasPrefix("local|claude|default|") && (0...100).contains($0.usedPercent)
            && ($0.resetsAt ?? 0) > options.nowMs }
        return claude + latestCodexQuota(codexFiles, nowMs: options.nowMs)
    }

    /// Quota windows only, without walking token logs. Cheap enough for every scheduler tick.
    public static func quotaReadings(options: LocalUsageScanOptions = LocalUsageScanOptions()) -> [QuotaReading] {
        mergedQuota(options, codexFiles: codexSessionFiles(options).1)
    }

    /// Latest Codex `rate_limits` with percentages from the newest sessions. Windows already reset are dropped.
    static func latestCodexQuota(_ files: [(URL, Int64)], nowMs: Int64) -> [QuotaReading] {
        for (url, mtime) in files.sorted(by: { $0.1 > $1.1 }).prefix(8) {
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in content.split(separator: "\n").reversed() where line.contains("\"used_percent\"") {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let payload = obj["payload"] as? [String: Any],
                      let limits = payload["rate_limits"] as? [String: Any] else { continue }
                let at = toEpochMs(obj["timestamp"]) ?? mtime
                let readings: [QuotaReading] = [("primary", "session"), ("secondary", "weekly")].compactMap { field, name in
                    guard let window = limits[field] as? [String: Any], let used = toDouble(window["used_percent"]) else { return nil }
                    let resets = toDouble(window["resets_at"]).map { Int64($0 * 1000) }
                    if let resets, resets <= nowMs { return nil }
                    let minutes = toInt(window["window_minutes"]) ?? 0
                    let fallback = name == "session" ? "5h" : "Weekly"
                    return QuotaReading(key: "local|codex|default|\(name)", label: "Codex " + (windowName(minutes) ?? fallback),
                                        usedPercent: used, windowMinutes: minutes,
                                        recordedAt: at, resetsAt: resets)
                }
                if limits["primary"] as? [String: Any] != nil || limits["secondary"] as? [String: Any] != nil { return readings }
            }
        }
        return []
    }

    /// Names a window by its length, so a 30-day Codex window is not called "5h".
    static func windowName(_ minutes: Int) -> String? {
        switch minutes {
        case 300: return "5h"
        case 10080: return "Weekly"
        case let m where m >= 1440 && m % 1440 == 0: return "\(m / 1440)d"
        case let m where m > 0 && m % 60 == 0: return "\(m / 60)h"
        default: return nil
        }
    }

    private static func extractText(_ value: Any?) -> String {
        if let s = value as? String { return s }
        guard let arr = value as? [[String: Any]] else { return "" }
        return arr.compactMap { $0["text"] as? String }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func toInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i >= 0 ? i : 0 }
        if let d = value as? Double, d.isFinite { return d >= 0 ? Int(d) : 0 }
        if let n = value as? NSNumber { return max(0, n.intValue) }
        return nil
    }

    private static func toInt64(_ value: Any?) -> Int64? {
        if let i = value as? Int64 { return i >= 0 ? i : 0 }
        if let i = value as? Int { return i >= 0 ? Int64(i) : 0 }
        if let d = value as? Double, d.isFinite { return d >= 0 ? Int64(d) : 0 }
        if let n = value as? NSNumber { return max(0, n.int64Value) }
        return nil
    }

    private static func toDouble(_ value: Any?) -> Double? {
        if let d = value as? Double, d.isFinite { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    private static let isoLock = NSLock()
    private static let isoFracFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlainFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// `2027-01-15T08:00:00.123Z`, the form in nearly every log line. The formatters are slow and take turns.
    static func utcMs(_ text: String) -> Int64? {
        let bytes = Array(text.utf8)
        guard bytes.count == 20 || bytes.count == 24, bytes.last == 0x5A, bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54,
              bytes[13] == 0x3A, bytes[16] == 0x3A, bytes.count == 20 || bytes[19] == 0x2E else { return nil }
        func number(_ from: Int, _ length: Int) -> Int? {
            var value = 0
            for byte in bytes[from..<from + length] {
                guard (0x30...0x39).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 0x30)
            }
            return value
        }
        guard let year = number(0, 4), let month = number(5, 2), let day = number(8, 2), let hour = number(11, 2), let minute = number(14, 2),
              let second = number(17, 2), let fraction = bytes.count == 24 ? number(20, 3) : 0,
              (1970...9999).contains(year), (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 60 else { return nil }
        var parts = tm()
        parts.tm_year = Int32(year - 1900); parts.tm_mon = Int32(month - 1); parts.tm_mday = Int32(day)
        parts.tm_hour = Int32(hour); parts.tm_min = Int32(minute); parts.tm_sec = Int32(second)
        return Int64(timegm(&parts)) * 1000 + Int64(fraction)
    }

    private static func toEpochMs(_ value: Any?) -> Int64? {
        if let num = toDouble(value), num > 0 {
            return num < 1e12 ? Int64((num * 1000.0).rounded()) : Int64(num.rounded())
        }
        if let str = value as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let quick = utcMs(str) { return quick }
            isoLock.lock()
            let d = isoFracFormatter.date(from: str) ?? isoPlainFormatter.date(from: str)
            isoLock.unlock()
            if let d { return Int64(d.timeIntervalSince1970 * 1000) }
        }
        return nil
    }
}
