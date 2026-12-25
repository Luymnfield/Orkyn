import SwiftUI
import ToolulaCore

/// Waits for the scan. It goes on when the sheet closes, because the owner may already be confirming on the phone.
@MainActor
final class FeishuConnect: ObservableObject {
    static let shared = FeishuConnect()

    @Published private(set) var page: URL?
    @Published private(set) var busy = false
    @Published var error: String?
    private var work: Task<Void, Never>?

    func start() {
        cancel()
        busy = true
        work = Task {
            do {
                let setup = try await FeishuSetup.begin()
                try Task.checkCancellation()
                page = setup.page
                let keys = try await setup.keys()
                try Task.checkCancellation()
                try BotOrchestrator.shared.connectFeishu(keys)
                ToastCenter.shared.show("飞书已连接", icon: "checkmark.circle.fill")
            } catch {
                if Task.isCancelled { return }
                self.error = error.localizedDescription
            }
            page = nil
            busy = false
        }
    }

    func cancel() {
        work?.cancel()
        work = nil
        page = nil
        busy = false
        error = nil
    }

    #if TOOLULA_SELFTEST
    func stand(_ url: URL?) { page = url; busy = url != nil }
    #endif
}
