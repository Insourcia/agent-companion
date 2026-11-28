import AgtCore
import Foundation

/// On-demand stop of a task (model-assisted search): kills the running provider process
/// (`claude -p`, curl) and prevents the following links and phases from running.
public final class LLMCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [() -> Void] = []

    public init() {}

    public static let reason = L("stopped on request")

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let hs = handlers
        handlers = []
        lock.unlock()
        hs.forEach { $0() }
    }

    /// Keeps `stop` for the cancellation; calls it right away if the stop was already requested.
    public func onCancel(_ stop: @escaping () -> Void) {
        lock.lock()
        if cancelled { lock.unlock(); stop(); return }
        handlers.append(stop)
        lock.unlock()
    }

    /// The process launched for this call is killed on stop.
    func watch(_ p: Process) {
        onCancel { if p.isRunning { p.terminate() } }
    }

    func check() throws {
        if isCancelled { throw LLMFailure(.cancelled, Self.reason) }
    }
}
