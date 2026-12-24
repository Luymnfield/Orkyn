import SwiftUI
import ToolulaCore

/// Tables and notebooks next to their source text.
struct DataPreview: View {
    enum Content { case table(DelimitedTable), notebook(Notebook), diagram(String), unreadable }
    let text: String
    let language: String
    @State private var content: Content?

    static func handles(_ language: String) -> Bool { ["csv", "tsv", "ipynb", "mmd", "mermaid"].contains(language) }

    var body: some View {
        Group {
            switch content {
            case .table(let table): TablePreview(table: table)
            case .notebook(let notebook): NotebookPreview(notebook: notebook)
            case .diagram(let code): MermaidView(code: code, page: true)
            case .unreadable: Text("这个文件的内容不完整，请切换到源码查看。").foregroundStyle(PelorusTheme.subtle)
            case nil: ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: text) {
            let read = await Task.detached(priority: .userInitiated) { [text, language] () -> Content in
                if ["mmd", "mermaid"].contains(language) { return .diagram(text) }
                if language == "ipynb" { return Notebook(text).map(Content.notebook) ?? .unreadable }
                return .table(DelimitedTable(text, tab: language == "tsv"))
            }.value
            if !Task.isCancelled { content = read }
        }
    }
}

private struct TablePreview: View {
    let table: DelimitedTable
    private let widths: [CGFloat]
    private let columns: Int
    /// Columns of numbers, which are easier to compare at the right.
    private let numeric: [Bool]

    init(table: DelimitedTable) {
        self.table = table
        let sample = [table.header] + table.rows.prefix(200)
        columns = sample.map(\.count).max() ?? 0
        widths = (0..<columns).map { i in min(320, max(64, CGFloat(sample.map { $0.indices.contains(i) ? $0[i].prefix(60).count : 0 }.max() ?? 0) * 8 + 24)) }
        numeric = (0..<columns).map { i in
            let values = table.rows.prefix(200).compactMap { $0.indices.contains(i) && !$0[i].isEmpty ? $0[i] : nil }
            return !values.isEmpty && values.allSatisfy { Double($0) != nil }
        }
    }

    private func line(_ cells: [String], number: String) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: number).font(.caption.monospacedDigit()).foregroundStyle(PelorusTheme.tertiary).frame(width: 52, alignment: .trailing).padding(.trailing, 10)
            ForEach(0..<columns, id: \.self) { i in
                let value = cells.indices.contains(i) ? cells[i] : ""
                Text(verbatim: value.replacingOccurrences(of: "\n", with: " ")).lineLimit(1).truncationMode(.tail)
                    .padding(.horizontal, 10).frame(width: widths[i], alignment: numeric[i] ? .trailing : .leading)
                    .help(Text(verbatim: value.count > 30 ? String(value.prefix(1000)) : ""))
            }
        }
        .frame(height: 28)
    }

    var body: some View {
        if columns == 0 { Text("这个表格是空的。").foregroundStyle(PelorusTheme.subtle) } else {
            VStack(spacing: 0) {
                GeometryReader { space in
                    ScrollView([.horizontal, .vertical]) {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                            Section {
                                ForEach(table.rows.indices, id: \.self) { i in
                                    line(table.rows[i], number: String(i + 1)).textSelection(.enabled).frame(minWidth: space.size.width, alignment: .leading).background(i % 2 == 1 ? PelorusTheme.sidebar.opacity(0.6) : .clear)
                                }
                            } header: {
                                line(table.header, number: "").font(.callout.weight(.semibold))
                                    .frame(minWidth: space.size.width, alignment: .leading).background(PelorusTheme.sidebar)
                                    .overlay(alignment: .bottom) { PaneLine() }
                            }
                        }
                        .font(.callout)
                        .frame(minWidth: space.size.width, minHeight: space.size.height, alignment: .topLeading)
                    }
                }
                HStack {
                    Text("\(String(table.rows.count)) 行 · \(String(columns)) 列")
                    if table.cut { Text("只显示前 \(String(DelimitedTable.rowLimit)) 行和 \(String(DelimitedTable.columnLimit)) 列").foregroundStyle(PelorusTheme.amber) }
                    Spacer()
                }
                .font(.caption).foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 12).frame(height: 26)
            }
        }
    }
}

private struct NotebookPreview: View {
    let notebook: Notebook

    var body: some View {
        if notebook.cells.isEmpty { Text("这个笔记本是空的。").foregroundStyle(PelorusTheme.subtle) } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) { ForEach(notebook.cells) { cell($0) } }
                    .frame(maxWidth: 820, alignment: .leading).padding(24).frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private func cell(_ cell: Notebook.Cell) -> some View {
        switch cell.kind {
        case .markdown where MarkdownPreview.canRender(cell.source): MarkdownText(text: cell.source)
        case .markdown, .raw: Text(verbatim: cell.source).font(.callout.monospaced()).textSelection(.enabled)
        case .code:
            HStack(alignment: .top, spacing: 10) {
                Text(verbatim: cell.number.map { "[\($0)]" } ?? "[ ]").font(.caption.monospacedDigit()).foregroundStyle(PelorusTheme.accentText).frame(width: 38, alignment: .trailing).padding(.top, 6)
                VStack(alignment: .leading, spacing: 8) {
                    CodeBlockView(lang: notebook.language, code: cell.source)
                    ForEach(Array(cell.outputs.enumerated()), id: \.offset) { output($0.element) }
                }
            }
        }
    }

    @ViewBuilder private func output(_ output: Notebook.Output) -> some View {
        switch output {
        case .text(let text), .error(let text):
            let failed = output == .error(text)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: text).font(.system(.callout, design: .monospaced)).foregroundStyle(failed ? PelorusTheme.danger : PelorusTheme.ink).textSelection(.enabled)
            }
            .fixedSize(horizontal: false, vertical: true).padding(.leading, 10).overlay(alignment: .leading) { Capsule().fill(failed ? PelorusTheme.danger : PelorusTheme.border).frame(width: 3) }
        case .picture(let data):
            if let image = WorkspacePreview.thumbnail(data) {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: min(image.size.width, 760), alignment: .leading).accessibilityLabel(Text("运行结果的图片"))
            }
        case .hidden: Text("这项结果只能在 Jupyter 里查看。").font(.caption).foregroundStyle(PelorusTheme.subtle)
        }
    }
}
