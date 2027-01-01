import SwiftUI

/// One place for short confirmations such as copied, saved or published.
@MainActor
final class ToastCenter: ObservableObject {
    static let shared = ToastCenter()

    struct Item: Identifiable, Equatable {
        let id = UUID()
        let text: LocalizedStringKey
        let icon: String
        static func == (a: Item, b: Item) -> Bool { a.id == b.id }
    }

    @Published private(set) var current: Item?
    private var hide: Task<Void, Never>?

    func show(_ text: LocalizedStringKey, icon: String = "checkmark.circle.fill") {
        let item = Item(text: text, icon: icon)
        current = item
        hide?.cancel()
        hide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, self?.current == item else { return }
            self?.current = nil
        }
    }
}

private struct ToastHost: ViewModifier {
    @ObservedObject private var center = ToastCenter.shared
    @ObservedObject private var keychain = KeychainWait.shared
    @ObservedObject private var memory = MemoryStore.shared

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            if let item = center.current {
                Label { Text(item.text) } icon: { Image(systemName: item.icon).foregroundStyle(PelorusTheme.live) }
                    .font(.callout.weight(.medium))
                    .foregroundStyle(PelorusTheme.ink)
                    .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                    .background(PelorusTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: Radius.card).stroke(PelorusTheme.border))
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                    .padding(Space.l)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .id(item.id)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .overlay(alignment: .topTrailing) {
            if keychain.waiting { KeychainNotice().padding(Space.l).padding(.top, 28).transition(.opacity) }
            else if memory.askingToShare { MemorySharingNotice().padding(Space.l).padding(.top, 28).transition(.opacity) }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: center.current)
        .animation(.easeOut(duration: 0.2), value: keychain.waiting)
        .animation(.easeOut(duration: 0.2), value: memory.askingToShare)
    }
}

extension View {
    /// Apply to each window root and sheet so confirmations appear above the active surface.
    func toastHost() -> some View { modifier(ToastHost()) }
}
