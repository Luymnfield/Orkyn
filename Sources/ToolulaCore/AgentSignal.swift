import Foundation
import notify

/// Wakes the app and its background helpers across processes. The database stays the only source of truth:
/// a lost notification only costs one tick.
public final class AgentSignal: @unchecked Sendable {
    public let ticks: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let timer: DispatchSourceTimer
    private let lock = NSLock()
    private var token: Int32 = NOTIFY_TOKEN_INVALID
    private var raised = false

    private static func name(_ session: UUID) -> String { "com.toolula.orkyn.agent." + session.uuidString }

    public static func post(_ session: UUID) { notify_post(name(session)) }

    public init(_ session: UUID, every interval: DispatchTimeInterval) {
        (ticks, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        let queue = DispatchQueue(label: "orkyn.agent-signal", qos: .userInitiated)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [continuation] in continuation.yield() }
        timer.resume()
        notify_register_dispatch(Self.name(session), &token, queue) { [weak self] _ in self?.raise() }
    }

    deinit {
        timer.cancel()
        if token != NOTIFY_TOKEN_INVALID { notify_cancel(token) }
        continuation.finish()
    }

    private func raise() {
        lock.withLock { raised = true }
        continuation.yield()
    }

    /// Whether a notification, rather than the timer, arrived since the last call.
    func consume() -> Bool {
        lock.withLock {
            defer { raised = false }
            return raised
        }
    }
}
