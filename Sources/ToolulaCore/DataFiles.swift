import Foundation

/// A table in a .csv or .tsv file, as far as a preview shows it.
public struct DelimitedTable: Sendable, Equatable {
    public static let rowLimit = 5000, columnLimit = 100
    public let header: [String], rows: [[String]]
    /// More rows or columns are in the file.
    public let cut: Bool

    /// Quoted fields may contain the separator, line breaks and doubled quotes. Excel in many countries writes semicolons.
    public init(_ text: String, tab: Bool = false) {
        let quote = UInt8(ascii: "\""), lf = UInt8(ascii: "\n"), cr = UInt8(ascii: "\r")
        var bytes = Array(text.utf8)[...]
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        let separator = tab ? UInt8(ascii: "\t") : Self.separator(bytes)
        var table: [[String]] = [], row: [String] = [], field: [UInt8] = [], quoted = false, cut = false, wide = false
        func close() { if row.count < Self.columnLimit { row.append(String(decoding: field, as: UTF8.self)) } else { wide = true }; field = [] }
        func end() { close(); if row != [""] { table.append(row) }; row = [] }
        var i = bytes.startIndex
        while i < bytes.endIndex {
            let c = bytes[i]
            if quoted {
                if c != quote { field.append(c) }
                else if i + 1 < bytes.endIndex, bytes[i + 1] == quote { field.append(quote); i += 1 }
                else { quoted = false }
            } else if c == quote, field.isEmpty { quoted = true }
            else if c == separator { close() }
            else if c == lf || c == cr {
                if c == cr, i + 1 < bytes.endIndex, bytes[i + 1] == lf { i += 1 }
                end()
                if table.count > Self.rowLimit { cut = i + 1 < bytes.endIndex; break }
            } else { field.append(c) }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty { end() }
        header = table.first ?? []
        rows = Array(table.dropFirst())
        self.cut = cut || wide
    }

    /// The most frequent candidate of the first line, outside quotes.
    private static func separator(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        var quoted = false, counts: [UInt8: Int] = [:]
        for c in bytes {
            if c == UInt8(ascii: "\"") { quoted.toggle() } else if !quoted {
                if c == UInt8(ascii: "\n") || c == UInt8(ascii: "\r") { break }
                counts[c, default: 0] += 1
            }
        }
        return [",", ";", "\t", "|"].map { UInt8(ascii: $0) }.reduce(UInt8(ascii: ",")) { (counts[$1] ?? 0) > (counts[$0] ?? 0) ? $1 : $0 }
    }
}

/// A Jupyter notebook for reading. Nothing in it is run, and its HTML is left out.
public struct Notebook: Sendable {
    public enum Output: Sendable, Equatable { case text(String), error(String), picture(Data), hidden }
    public struct Cell: Identifiable, Sendable {
        public enum Kind: Sendable { case markdown, code, raw }
        public let id: Int, kind: Kind, source: String, number: Int?, outputs: [Output]
    }
    public let language: String, cells: [Cell]
    static let textLimit = 20_000

    public init?(_ text: String) {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let list = root["cells"] as? [[String: Any]] else { return nil }
        func joined(_ value: Any?) -> String { (value as? [String])?.joined() ?? value as? String ?? "" }
        func short(_ text: String) -> String { text.count > Self.textLimit ? String(text.prefix(Self.textLimit)) + "\n…" : text }
        func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression) }
        let meta = root["metadata"] as? [String: Any]
        language = (meta?["language_info"] as? [String: Any])?["name"] as? String ?? (meta?["kernelspec"] as? [String: Any])?["language"] as? String ?? "python"
        cells = list.enumerated().map { index, cell in
            let type = cell["cell_type"] as? String
            let outputs = (cell["outputs"] as? [[String: Any]] ?? []).map { output -> Output in
                if output["output_type"] as? String == "error" {
                    let trace = plain((output["traceback"] as? [String] ?? []).joined(separator: "\n"))
                    return .error(short(trace.isEmpty ? "\(output["ename"] ?? ""): \(output["evalue"] ?? "")" : trace))
                }
                if output["output_type"] as? String == "stream" { return .text(short(plain(joined(output["text"])))) }
                let data = output["data"] as? [String: Any] ?? [:]
                for type in ["image/png", "image/jpeg"] {
                    if let picture = Data(base64Encoded: joined(data[type]), options: .ignoreUnknownCharacters), !picture.isEmpty { return .picture(picture) }
                }
                let text = plain(joined(data["text/plain"]))
                return text.isEmpty ? .hidden : .text(short(text))
            }
            return Cell(id: index, kind: type == "markdown" ? .markdown : type == "code" ? .code : .raw, source: joined(cell["source"]), number: cell["execution_count"] as? Int, outputs: outputs)
        }
    }
}
