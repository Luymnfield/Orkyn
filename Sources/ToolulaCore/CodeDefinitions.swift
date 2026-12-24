import Foundation

/// Finds where a name is declared by the way declarations look. It needs no language server and no build,
/// so it cannot tell apart two things with the same name: then all places are offered, the likeliest first.
public enum CodeDefinitions {
    public struct Place: Sendable, Equatable {
        public let path: String, line: Int, text: String
    }
    static let families: [[String]] = [["swift", "m", "mm", "h"], ["js", "jsx", "ts", "tsx", "mjs", "cjs", "vue", "svelte"], ["py", "pyi"], ["go"], ["rs"], ["java", "kt", "kts", "scala", "groovy"],
                                       ["c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm"], ["cs"], ["rb"], ["php"], ["sh", "bash", "zsh"], ["dart"], ["lua"], ["ex", "exs"], ["sql"]]

    /// The name around a position, in UTF-16 like the editor's.
    public static func name(in text: String, at location: Int) -> String? {
        let source = text as NSString
        guard location >= 0, location <= source.length else { return nil }
        func part(_ i: Int) -> Bool {
            guard i >= 0, i < source.length, let scalar = Unicode.Scalar(source.character(at: i)) else { return false }
            return scalar == "_" || scalar == "$" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
        }
        var start = location, end = location
        while part(start - 1) { start -= 1 }
        while part(end) { end += 1 }
        guard end > start, end - start <= 200 else { return nil }
        let word = source.substring(with: NSRange(location: start, length: end - start))
        return word.first!.isNumber ? nil : word
    }

    /// Reads files, so call it off the main thread. `text` is the open file as it is in the editor.
    public static func find(_ name: String, from path: String, line: Int, text: String, in files: WorktreeFiles, limit: Int = 20) throws -> [Place] {
        let kind = (path as NSString).pathExtension.lowercased()
        let related = Set(families.filter { $0.contains(kind) }.joined() + [kind])
        let word = NSRegularExpression.escapedPattern(for: name), edge = #"(?![\w$])"#
        // Types and functions, wherever they are.
        let strong = try NSRegularExpression(pattern: #"(?<![\w$.])(?:func|fun|fn|def|defp|defmodule|function\*?|class|struct|enum|protocol|interface|trait|union|actor|extension type|type|typealias|typedef|namespace|module|mod|macro_rules!|record|object|table|view)\s+(?:\([^)]*\)\s*)?(?:self\.)?`?"# + word + "`?" + edge)
        // Values. Elsewhere they count only near the margin: deeper ones are local.
        let value = try NSRegularExpression(pattern: #"(?<![\w$.])(?:let|var|const|val|static|final|case|#define|local|readonly)\s+(?:mut\s+)?`?"# + word + "`?" + edge)
        // Functions without a keyword, as in C, Java and TypeScript classes.
        let method = try NSRegularExpression(pattern: #"^\s*(?!return\b|await\b|else\b|new\b|throw\b|case\b|if\b|while\b|for\b|switch\b|yield\b|goto\b|delete\b)(?:[\w$<>\[\],*&:?~]+\s+)*[*&]*(?:\w+::)?"# + word + #"\s*(?:<[^>]*>)?\([^;]*\)?[^;=]*\{\s*$"#)
        let keywordless = !["swift", "py", "pyi", "go", "rs", "rb", "lua", "ex", "exs", "kt", "sql"].contains(kind)
        let python = ["py", "pyi", "rb"].contains(kind) ? try NSRegularExpression(pattern: "^\\s*" + word + #"\s*(?::[^=]+)?=(?!=)"#) : nil
        var found: [(rank: Int, place: Place)] = []

        func scan(_ file: String, _ content: String) throws {
            guard content.contains(name) else { return }
            let here = file == path
            var number = 0, block = false
            content.enumerateLines { raw, stop in
                number += 1
                if number % 500 == 0, Task.isCancelled { stop = true; return }
                if block { if raw.contains("*/") { block = false }; return }
                let start = raw.drop { $0 == " " || $0 == "\t" }
                if start.hasPrefix("/*") { block = !raw.contains("*/"); return }
                guard raw.utf8.count <= 2000, raw.contains(name), !start.hasPrefix("//"), !start.hasPrefix("* ") , !(start.hasPrefix("#") && !start.hasPrefix("#define")) else { return }
                let all = NSRange(location: 0, length: raw.utf16.count)
                func hit(_ pattern: NSRegularExpression) -> Bool { pattern.firstMatch(in: raw, range: all) != nil }
                let indent = raw.count - start.count
                let rank: Int
                if hit(strong) { rank = here ? 0 : 1 }
                else if hit(value) || python.map(hit) == true {
                    if here { rank = number <= line ? 0 : 2 } else if indent <= 4 { rank = 3 } else { return }
                } else if keywordless, hit(method) { rank = here ? 1 : 2 }
                else { return }
                found.append((rank, Place(path: file, line: number, text: String(start.prefix(140)))))
            }
            try Task.checkCancellation()
        }
        try scan(path, text)
        for file in files.paths where file != path && related.contains((file as NSString).pathExtension.lowercased()) {
            try Task.checkCancellation()
            guard found.count < 500, let content = try? files.text(at: file, limit: 1024 * 1024) else { continue }
            try scan(file, content)
        }
        // In the same file the nearest one above the cursor is usually meant.
        func distance(_ place: Place) -> Int { place.path == path ? abs(line - place.line) : 0 }
        return found.sorted { ($0.rank, distance($0.place), $0.place.path, $0.place.line) < ($1.rank, distance($1.place), $1.place.path, $1.place.line) }.prefix(limit).map(\.place)
    }
}
