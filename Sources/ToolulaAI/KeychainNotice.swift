import SwiftUI
import ToolulaCore

/// Whether macOS is asking for the Mac password before Orkyn may read a saved sign-in.
@MainActor
final class KeychainWait: ObservableObject {
    static let shared = KeychainWait()
    @Published private(set) var waiting = false

    private init() {
        KeychainItems.onWait { waiting in Task { @MainActor in KeychainWait.shared.waiting = waiting } }
    }
}

/// Stays until macOS has its answer.
struct KeychainNotice: View {
    var body: some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: "key.fill").foregroundStyle(PelorusTheme.amber)
            VStack(alignment: .leading, spacing: 4) {
                Text("macOS 在等你的密码").font(.callout.weight(.semibold))
                Text("Orkyn 要读取你保存的登录信息。请在系统窗口里输入 Mac 密码，再点“始终允许”。系统窗口可能被别的窗口挡住了。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(PelorusTheme.ink)
        .padding(Space.m).frame(width: 340, alignment: .leading)
        .background(PelorusTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card).stroke(PelorusTheme.border))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .accessibilityElement(children: .combine)
    }
}
