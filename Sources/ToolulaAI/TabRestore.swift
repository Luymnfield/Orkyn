import SwiftUI
import ToolulaCore
import WebKit

/// What is written but not sent yet, so that it is still there after a restart.
enum UnsentText {
    static let start = "start", chat = "chat"
    private static func key(_ name: String) -> String { "unsent." + name }
    static func load(_ name: String) -> String { UserDefaults.standard.string(forKey: key(name)) ?? "" }
    static func save(_ text: String, _ name: String) {
        if text.isEmpty { UserDefaults.standard.removeObject(forKey: key(name)) } else { UserDefaults.standard.set(text, forKey: key(name)) }
    }
}

/// Back and forward history and the place on the page, for each web page tab.
@MainActor
enum BrowserMemory {
    private static let views = NSMapTable<NSString, WKWebView>(keyOptions: .copyIn, valueOptions: .weakMemory)

    static func watch(_ view: WKWebView, _ page: String) { views.setObject(view, forKey: page as NSString) }

    static func save(_ page: String) {
        guard RestoreStore.enabled, let view = views.object(forKey: page as NSString), view.url != nil, let state = view.interactionState as? Data else { return }
        RestoreStore.shared.savePage(page, state)
    }

    static func saveAll() { for page in views.keyEnumerator().allObjects.compactMap({ $0 as? String }) { save(page) } }

    /// `false` when there is nothing to go back to.
    static func restore(_ view: WKWebView, _ page: String) -> Bool {
        guard RestoreStore.enabled, let state = RestoreStore.shared.page(page) else { return false }
        view.interactionState = state
        return view.backForwardList.currentItem != nil
    }
}

/// Offers what ran in a terminal before the restart. It is the user who starts it.
struct RunAgainBar: View {
    let name: String
    let run: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("上次在这里运行：").foregroundStyle(PelorusTheme.subtle)
            Text(verbatim: name).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).help(Text(verbatim: name))
            Spacer(minLength: 8)
            Button("再次运行", action: run).buttonStyle(.studioSoft).controlSize(.small)
            Button(action: dismiss) { Image(systemName: "xmark").accessibilityLabel(Text("关闭")) }
                .buttonStyle(.plain).focusEffectDisabled().foregroundStyle(PelorusTheme.subtle).help(Text("关闭"))
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(PelorusTheme.sidebar)
    }
}
