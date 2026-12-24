import Foundation

/// Parsed logs of agents. A file is read again only after it changed.
final class UsageFiles: @unchecked Sendable {
    static let shared = UsageFiles()
    typealias Parsed = (records: [LocalUsageScanner.RawRecord], rateLimits: [RateLimitWarning])
    private let lock = NSLock()
    private var known: [String: (size: Int, modified: Int64, parsed: Parsed)] = [:]

    func read(_ file: URL, _ modified: Int64, _ parse: () -> Parsed) -> Parsed {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? -1
        let hit = lock.withLock { known[file.path] }
        if let hit, hit.size == size, hit.modified == modified { return hit.parsed }
        let parsed = autoreleasepool { parse() }
        lock.withLock { known[file.path] = (size, modified, parsed) }
        return parsed
    }
}

/// What agents used on one day, with one model, in one folder.
public struct UsageCell: Sendable, Equatable {
    public let day: Date
    public let agent: UsageAgentKind
    public let model: String
    public let project: String?
    public var tokens: TokenBreakdown
    public var answers: Int
}

public enum UsageHistory {
    /// Reads the logs that agents keep on this Mac. Takes seconds for the first call and much less afterwards.
    public static func load(days: Int = 30, options: LocalUsageScanOptions = LocalUsageScanOptions(), calendar: Calendar = .current) -> [UsageCell] {
        typealias Scanner = LocalUsageScanner
        let now = Date(timeIntervalSince1970: Double(options.nowMs) / 1000)
        let first = calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: now)) ?? now
        let since = Int64(first.timeIntervalSince1970 * 1000), home = options.homeDirectory, nowMs = options.nowMs

        var files: [(url: URL, modified: Int64, parse: @Sendable (URL, Int64) -> UsageFiles.Parsed)] = []
        func add(_ found: [(URL, Int64)], _ parse: @escaping @Sendable (URL, Int64) -> UsageFiles.Parsed) {
            files += found.filter { $0.1 >= since }.map { ($0.0, $0.1, parse) }
        }
        add(Scanner.collectFiles(under: home.appendingPathComponent(".claude/projects")) { $0.pathExtension == "jsonl" }) {
            Scanner.parseClaudeFile($0, fallbackMtimeMs: $1, nowMs: nowMs)
        }
        add(Scanner.collectFiles(under: home.appendingPathComponent(".gemini/antigravity/brain")) { $0.lastPathComponent == "transcript.jsonl" }) {
            Scanner.parseAntigravityTranscript($0, fallbackMtimeMs: $1, nowMs: nowMs)
        }
        add(Scanner.collectFiles(under: home.appendingPathComponent(".gemini/tmp")) { $0.pathExtension == "json" && $0.path.contains("/chats/") }
            + Scanner.collectFiles(under: home.appendingPathComponent(".gemini/sessions")) { $0.pathExtension == "json" }) {
            (Scanner.parseGeminiChatFile($0, fallbackMtimeMs: $1), [])
        }
        add(Scanner.codexSessionFiles(options).1) { Scanner.parseCodexFile($0, fallbackMtimeMs: $1, nowMs: nowMs) }

        // The largest first, so that no single one is left over at the end.
        let sized = files.map { file in (file, (try? file.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }.sorted { $0.1 > $1.1 }.map(\.0)
        let lock = NSLock()
        nonisolated(unsafe) var records: [String: Scanner.RawRecord] = [:]
        DispatchQueue.concurrentPerform(iterations: sized.count) { index in
            let file = sized[index]
            let found = UsageFiles.shared.read(file.url, file.modified) { file.parse(file.url, file.modified) }.records
            lock.withLock {
                // A continued conversation repeats earlier answers in a new file. Each counts once, on its first day.
                for record in found where record.timestampMs >= since {
                    if let known = records[record.dedupeKey],
                       (known.total, -known.timestampMs) >= (record.total, -record.timestampMs) { continue }
                    records[record.dedupeKey] = record
                }
            }
        }

        struct Key: Hashable { let day: Date, agent: UsageAgentKind, model: String, project: String? }
        var sums: [Key: (TokenBreakdown, Int)] = [:]
        for record in records.values {
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(record.timestampMs) / 1000))
            let key = Key(day: day, agent: record.agent, model: record.model, project: record.project)
            let sum = sums[key] ?? (TokenBreakdown(), 0)
            sums[key] = (TokenBreakdown(input: sum.0.input + record.input, output: sum.0.output + record.output,
                                        cacheCreation: sum.0.cacheCreation + record.cacheCreation, cacheRead: sum.0.cacheRead + record.cacheRead), sum.1 + 1)
        }
        return sums.map { UsageCell(day: $0.day, agent: $0.agent, model: $0.model, project: $0.project, tokens: $1.0, answers: $1.1) }
            .sorted { ($0.day, $0.agent.rawValue, $0.model, $0.project ?? "") < ($1.day, $1.agent.rawValue, $1.model, $1.project ?? "") }
    }
}
