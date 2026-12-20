import Foundation

/// Plain-text viewport for cursor-addressed CLI prompts. Raw PTY bytes remain available to subscribers.
final class AgentTerminalScreen {
    private enum State { case text, escape, csi, osc, oscEscape, charset }
    private var state = State.text
    private var control = ""
    private var bytes = [UInt8]()
    private var lines = [[String]]()
    private var row = 0, col = 0, width = 0
    private var saved = (0, 0)
    private var history = [String]()

    init(rows: UInt16, cols: UInt16) { resize(rows: rows, cols: cols) }

    func resize(rows: UInt16, cols: UInt16) {
        let height = min(300, max(1, Int(rows)))
        width = min(600, max(1, Int(cols)))
        while lines.count > height {
            if row >= height { lines.removeFirst(); row -= 1 } else { lines.removeLast() }
        }
        while lines.count < height { lines.append([]) }
        col = min(col, width - 1)
    }

    var text: String {
        var visible = lines.map { $0.joined() }
        while visible.last?.isEmpty == true { visible.removeLast() }
        return (history + visible).joined(separator: "\n")
    }

    func feed(_ chunk: Data) {
        for byte in chunk {
            switch state {
            case .text:
                switch byte {
                case 27: state = .escape
                case 8: col = max(0, col - 1)
                case 9: col = min(width - 1, (col / 8 + 1) * 8)
                case 10: newline()
                case 13: col = 0
                case 32...126: put(String(UnicodeScalar(byte)), cells: 1)
                case 128...255:
                    bytes.append(byte)
                    let count = bytes[0] < 224 ? 2 : bytes[0] < 240 ? 3 : 4
                    if bytes.count == count {
                        let glyph = String(decoding: bytes, as: UTF8.self)
                        let code = glyph.unicodeScalars.first?.value ?? 0
                        let wide = (0x2e80...0xa4cf).contains(code) || (0xac00...0xd7a3).contains(code)
                            || (0xff01...0xff60).contains(code) || code >= 0x1f300
                        put(glyph, cells: wide ? 2 : 1)
                        bytes.removeAll(keepingCapacity: true)
                    }
                default: break
                }
            case .escape:
                state = .text
                switch byte {
                case 91: state = .csi; control = ""
                case 93, 80: state = .osc
                case 40, 41: state = .charset
                case 55: saved = (row, col)
                case 56: row = min(saved.0, lines.count - 1); col = min(saved.1, width - 1)
                default: break
                }
            case .csi:
                if (64...126).contains(byte) {
                    apply(byte)
                    state = .text
                } else if control.count < 64 { control.append(Character(UnicodeScalar(byte))) }
            case .osc:
                if byte == 7 { state = .text }
                if byte == 27 { state = .oscEscape }
            case .oscEscape: state = byte == 92 ? .text : .osc
            case .charset: state = .text
            }
        }
    }

    private func put(_ glyph: String, cells: Int) {
        if col >= width { col = 0; newline() }
        while lines[row].count < col + cells { lines[row].append(" ") }
        lines[row][col] = glyph
        if cells == 2 { lines[row][col + 1] = "" }
        col += cells
    }

    private func newline() {
        if row + 1 < lines.count { row += 1; return }
        history.append(lines.removeFirst().joined())
        if history.count > 500 { history.removeFirst(100) }
        lines.append([])
    }

    private func apply(_ code: UInt8) {
        guard !control.hasPrefix("?"), code != 109 else { return }
        let params = control.split(separator: ";", omittingEmptySubsequences: false).map { min(999, max(0, Int($0) ?? 0)) }
        let n = params.first ?? 0
        let distance = max(1, n)
        switch code {
        case 65: row = max(0, row - distance)
        case 66: row = min(lines.count - 1, row + distance)
        case 67: col = min(width - 1, col + distance)
        case 68: col = max(0, col - distance)
        case 71: col = min(width - 1, distance - 1)
        case 72, 102:
            row = min(lines.count - 1, distance - 1)
            col = min(width - 1, max(0, (params.dropFirst().first ?? 1) - 1))
        case 74:
            if n == 3 { history.removeAll() }
            if n == 2 { lines = Array(repeating: [], count: lines.count) }
            if n == 0 {
                clearToEnd()
                for index in (row + 1)..<lines.count { lines[index] = [] }
            }
        case 75:
            if n == 2 { lines[row] = [] }
            if n == 0 { clearToEnd() }
        default: break
        }
    }

    private func clearToEnd() {
        if col < lines[row].count { lines[row].removeSubrange(col...) }
    }
}
