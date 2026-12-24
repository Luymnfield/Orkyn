import SwiftUI
import PDFKit
import ImageIO
import ToolulaCore

enum WorkspacePreview {
    case pdf(Data)
    case image(CGImage, Int, Int)

    static func handles(_ path: String) -> Bool {
        ["pdf", "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp", "avif"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    static func thumbnail(_ bytes: Data) -> NSImage? {
        guard case .image(let image, let width, let height)? = try? picture(bytes) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: width, height: height))
    }

    static func read(root: URL, path: String) throws -> WorkspacePreview {
        let bytes = try WorktreeFiles.previewBytes(root: root, path: path)
        if (path as NSString).pathExtension.lowercased() == "pdf" { return .pdf(bytes) }
        return try picture(bytes)
    }

    private static func picture(_ bytes: Data) throws -> WorkspacePreview {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 150_000_000 / height else { throw CocoaError(.fileReadCorruptFile) }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceShouldCacheImmediately: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 4096]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        return .image(image, width, height)
    }
}

private struct WorkspacePDF: NSViewRepresentable {
    let document: PDFDocument
    let scale: CGFloat

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = document
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
        if scale == 1 { view.autoScales = true }
        else {
            view.autoScales = false
            view.scaleFactor = view.scaleFactorForSizeToFit * scale
        }
    }
}

struct WorkspacePreviewView: View {
    let root: URL
    let path: String
    @ObservedObject var workbench: WorkbenchState
    @State private var scale: CGFloat = 1
    @State private var reload = UUID()
    @State private var document: PDFDocument?
    @State private var bitmap: CGImage?
    @State private var description = ""
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(verbatim: path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(verbatim: description).font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                Button { scale = max(0.5, scale / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(scale <= 0.5).accessibilityLabel("缩小")
                Button("适应窗口") { scale = 1 }.fixedSize()
                Button { scale = min(5, scale * 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(scale >= 5).accessibilityLabel("放大")
                Button { reload = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("刷新文件").help("刷新文件")
            }
            .buttonStyle(.plain).padding(.horizontal, 12).frame(height: 38).background(PelorusTheme.sidebar)
            PaneLine()
            Group {
                if let document {
                    WorkspacePDF(document: document, scale: scale)
                } else if let bitmap {
                    GeometryReader { proxy in
                        let fit = min(proxy.size.width / CGFloat(bitmap.width), proxy.size.height / CGFloat(bitmap.height))
                        ScrollView([.horizontal, .vertical]) {
                            Image(decorative: bitmap, scale: 1).resizable()
                                .frame(width: CGFloat(bitmap.width) * fit * scale, height: CGFloat(bitmap.height) * fit * scale)
                                .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                                .accessibilityLabel(Text(verbatim: path))
                        }
                    }
                } else if let error {
                    Text(verbatim: error).foregroundStyle(PelorusTheme.subtle).padding()
                } else { ProgressView() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(PelorusTheme.canvas)
        .onChange(of: workbench.gitRevision) { _, _ in reload = UUID() }
        .task(id: reload) {
            error = nil
            document = nil
            bitmap = nil
            description = ""
            scale = 1
            do {
                let item = try await Task.detached(priority: .userInitiated) { [root, path] in
                    try WorkspacePreview.read(root: root, path: path)
                }.value
                guard !Task.isCancelled else { return }
                switch item {
                case .pdf(let data):
                    guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount > 0 else {
                        error = String(localized: "无法预览此 PDF，请检查文件是否损坏或已加密。")
                        return
                    }
                    description = String(localized: "\(pdf.pageCount) 页")
                    document = pdf
                case .image(let image, let width, let height):
                    description = "\(width) × \(height) px"
                    bitmap = image
                }
            } catch {
                guard !Task.isCancelled else { return }
                if case WorktreeFiles.ReadError.tooLarge = error {
                    self.error = String(localized: "图片和 PDF 预览上限为 64 MB。")
                } else { self.error = error.localizedDescription }
            }
        }
    }
}

struct MarkdownPreview: View {
    let text: String

    static func canRender(_ text: String) -> Bool {
        guard text.utf8.count <= 256 * 1024 else { return false }
        var lines = 0, cells = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            lines += 1
            let pipes = line.utf8.filter { $0 == 124 }.count
            cells += pipes
            guard lines <= 3000, pipes <= 80, cells <= 4000 else { return false }
        }
        return true
    }

    var body: some View {
        if Self.canRender(text) {
            ScrollView {
                MarkdownText(text: text)
                    .frame(maxWidth: 760, alignment: .leading).padding(24)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        } else {
            Text("文档过长或表格过大，请切换到源码查看。").padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
