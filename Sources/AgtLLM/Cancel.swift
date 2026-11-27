import Foundation

/// Arrêt d'une tâche à la demande (recherche par le modèle) : tue le processus du fournisseur en cours
/// (`claude -p`, curl) et empêche les maillons et les phases suivants.
public final class LLMCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [() -> Void] = []

    public init() {}

    public static let reason = "arrêtée à la demande"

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

    /// Retient `stop` pour l'arrêt ; l'appelle tout de suite si l'arrêt est déjà demandé.
    public func onCancel(_ stop: @escaping () -> Void) {
        lock.lock()
        if cancelled { lock.unlock(); stop(); return }
        handlers.append(stop)
        lock.unlock()
    }

    /// Le processus lancé pour cet appel est tué à l'arrêt.
    func watch(_ p: Process) {
        onCancel { if p.isRunning { p.terminate() } }
    }

    func check() throws {
        if isCancelled { throw LLMFailure(.annulee, Self.reason) }
    }
}
