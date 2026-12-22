import AppKit

/// The system's About window with the maker and the website.
@MainActor
enum AboutPanel {
    static let website = URL(string: "https://toolula.com")!

    static var credits: NSAttributedString {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        center.paragraphSpacing = 4
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let text = NSMutableAttributedString(string: "by Toolula\n", attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: center])
        text.append(NSAttributedString(string: "toolula.com", attributes: [.font: font, .link: website, .paragraphStyle: center]))
        return text
    }

    static func show() {
        NSApplication.shared.activate()
        NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}
