import Foundation

/// Reads the line-based transcripts of other tools. Long conversations reach hundreds of megabytes, mostly pictures and tool output.
enum TranscriptFile {
    /// Collects entries from one line at a time.
    typealias Parser = (handle: (Data) -> Void, entries: () -> [AgentEntry])

    private static let longestLine = 16 * 1024 * 1024

    /// Calls `body` for each line that starts in `start..<end`, until it returns false. A line cut off at `start` is skipped.
    static func lines(_ file: URL, from start: UInt64 = 0, to end: UInt64 = .max, _ body: (Data) -> Bool) throws {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        // One byte earlier: a line that begins exactly at `start` counts.
        var skipping = start > 0, offset = start > 0 ? start - 1 : 0
        try reader.seek(toOffset: offset)
        var pending = Data()
        while true {
            let going: Bool = try autoreleasepool {
                guard let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                pending.append(chunk)
                var from = pending.startIndex
                while let newline = pending[from...].firstIndex(of: 10) {
                    let length = UInt64(newline - from + 1)
                    if skipping { skipping = false }
                    else if offset >= end { return false }
                    else if newline - from <= longestLine, newline > from,
                            !autoreleasepool(invoking: { body(Data(pending[from..<newline])) }) { offset = end; return false }
                    offset += length
                    from = newline + 1
                }
                pending = Data(pending[from...])
                if pending.count > longestLine {
                    offset += UInt64(pending.count)
                    pending = Data()
                    skipping = true
                }
                return true
            }
            if !going { break }
        }
        // The last line may have no line break.
        if offset < end, !skipping, !pending.isEmpty { _ = body(pending) }
    }

    /// The last `limit` entries and the original request. Starts near the end and goes back only as far as needed.
    static func latest(_ file: URL, limit: Int, window: UInt64 = 4 * 1024 * 1024, parser: () -> Parser) throws -> [AgentEntry] {
        let size = UInt64((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? 0)
        var window = window
        while window < size {
            let start = size - window, tail = parser()
            try lines(file, from: start) { tail.handle($0); return true }
            let found = tail.entries()
            if found.count > limit {
                let head = parser()
                var first: AgentEntry?
                try lines(file, to: start) { head.handle($0); first = head.entries().first { $0.kind == .user }; return first == nil }
                guard let first else { return ClaudeSessionImport.bounded(found, limit: limit) }
                return [first, AgentEntry(.interrupted, detail: "omitted")] + found.suffix(limit - 2)
            }
            // As far back as the entries so far suggest, and a bit more.
            let guess = found.isEmpty ? 8 : Double(limit) / Double(found.count) * 1.25
            window = UInt64(Double(window) * min(8, max(1.5, guess)))
        }
        let all = parser()
        try lines(file) { all.handle($0); return true }
        return ClaudeSessionImport.bounded(all.entries(), limit: limit)
    }
}

/// What was read from a file, for as long as the file stays the same.
final class FileMemo<Value: Sendable>: @unchecked Sendable {
    private struct Entry { let date: Date, size: Int, value: Value?; var used: Int }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock = 0
    private let most: Int

    init(most: Int = 5000) { self.most = most }

    func value(_ file: URL, _ read: () -> Value?) -> Value? {
        // A new URL, because an old one can hold on to outdated values.
        guard let now = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = now.contentModificationDate, let size = now.fileSize else { return read() }
        lock.lock()
        clock += 1
        if let known = entries[file.path], known.date == date, known.size == size {
            entries[file.path]?.used = clock
            lock.unlock()
            return known.value
        }
        lock.unlock()
        let value = read()
        lock.lock()
        defer { lock.unlock() }
        entries[file.path] = Entry(date: date, size: size, value: value, used: clock)
        if entries.count > most {
            let old = entries.sorted { $0.value.used < $1.value.used }.prefix(most / 5)
            for (path, _) in old { entries[path] = nil }
        }
        return value
    }
}
