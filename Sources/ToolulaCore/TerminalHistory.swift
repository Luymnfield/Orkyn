import Foundation
import SwiftTerm

extension String {
    /// As one word of a shell command.
    public var shellQuoted: String {
        !isEmpty && allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./:@=,+".contains($0)) }) ? self
            : "'" + replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Turns recorded terminal output into plain coloured lines. Replaying the record itself would leave a new shell
/// in the old program's modes, and answer questions that program once asked.
enum TerminalHistory {
    private final class Silent: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    static func lines(_ output: Data, rows: Int, cols: Int, limit: Int = 5_000, bytes: Int = 256 * 1024) -> Data {
        guard !output.isEmpty else { return Data() }
        let delegate = Silent()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: max(20, min(cols, 600)), rows: max(5, min(rows, 300)), scrollback: limit))
        terminal.feed(byteArray: Array(outsideFullScreen(output)))
        // The page of a full-screen program is not part of the history.
        if terminal.isCurrentBufferAlternate { terminal.feed(text: "\u{1b}[?1049l") }
        var result: [String] = [], line = ""
        var row = terminal.buffer.totalLinesTrimmed
        while let cells = terminal.getScrollInvariantLine(row: row) {
            if !cells.isWrapped, row > terminal.buffer.totalLinesTrimmed { result.append(line); line = "" }
            line += text(cells, terminal, continues: terminal.getScrollInvariantLine(row: row + 1)?.isWrapped == true)
            row += 1
        }
        result.append(line)
        while result.last?.isEmpty == true { result.removeLast() }
        var kept: [String] = [], size = 0
        for line in result.reversed() {
            size += line.utf8.count + 2
            guard size <= bytes else { break }
            kept.append(line)
        }
        return Data(kept.reversed().map { $0 + "\r\n" }.joined().utf8)
    }

    /// The record is cut at the front. When it begins within a full-screen program, that part is unreadable.
    private static func outsideFullScreen(_ output: Data) -> Data {
        let leave = output.range(of: Data("\u{1b}[?1049l".utf8)), enter = output.range(of: Data("\u{1b}[?1049h".utf8))
        guard let leave, enter.map({ leave.lowerBound < $0.lowerBound }) ?? true else { return output }
        return output[leave.upperBound...]
    }

    private static func plain(_ attribute: Attribute) -> Bool {
        attribute.style == .none && attribute.underlineStyle == .none && attribute.fg == .defaultColor
            && (attribute.bg == .defaultColor || attribute.bg == .defaultInvertedColor)
    }

    private static func text(_ cells: BufferLine, _ terminal: Terminal, continues: Bool) -> String {
        var end = cells.count
        if !continues {
            while end > 0 {
                let cell = cells[end - 1]
                guard terminal.getText(for: cell).allSatisfy({ $0 == " " || $0 == "\0" }), plain(cell.attribute) else { break }
                end -= 1
            }
        }
        var result = "", current = "0", column = 0
        while column < end {
            let cell = cells[column]
            let style = plain(cell.attribute) ? "0" : cell.attribute.sgrParameters()
            if style != current {
                current = style
                result += "\u{1b}[" + style + "m"
            }
            let glyph = terminal.getText(for: cell)
            result += glyph.isEmpty || glyph == "\0" ? " " : glyph
            column += max(1, Int(cell.width))
        }
        return current == "0" ? result : result + "\u{1b}[0m"
    }
}
