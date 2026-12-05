import AgtCore
import AgtLifecycle
import Foundation

/// Reopens a session that is closed or asleep when a team-space message waits in its queue (`BusDelivery.wakeups`):
/// the thread stays with the session that knows the topic, rather than going to whichever session is open. Resumed in a
/// new tab, the session's watch (`agco hook rewake`) then hands it the message with the auto-wake safeguard.
extension Services {
    nonisolated(unsafe) static var busWakeTimer: DispatchSourceTimer?
    static let busWakeQueue = DispatchQueue(label: "agcod.bus.wakeups", qos: .utility)
    /// Newest message each session was reopened for, read and written on `busWakeQueue` only: one attempt per new
    /// message, so a session that fails to resume, or that the user closes again, is not reopened at every pass.
    nonisolated(unsafe) static var busWoken: [String: Int64] = [:]

    static func startBusWakeups(_ d: Daemon) {
        let t = DispatchSource.makeTimerSource(queue: busWakeQueue)
        t.schedule(deadline: .now() + 30, repeating: 20)
        t.setEventHandler { runBusWakeups(d) }
        t.resume()
        busWakeTimer = t
    }

    /// Sessions reopened per pass at most: after the Mac wakes from sleep, a backlog opens a few tabs every 20 s rather
    /// than all at once.
    static let busWakesPerPass = 3

    static func runBusWakeups(_ d: Daemon) {
        guard let due = try? d.db.read({ try BusDelivery.wakeups($0, now: nowMs()) }) else { return }
        for w in due.filter({ busWoken[$0.session] != $0.newest }).prefix(busWakesPerPass) {
            busWoken[w.session] = w.newest
            wakeForBus(w)
        }
    }

    static func wakeForBus(_ w: BusDelivery.Wakeup) {
        let title = (try? lifecycle.target(w.session))?.title ?? String(w.session.prefix(8))
        let thread = w.room.split(separator: " ").last.map(String.init) ?? w.room
        do {
            _ = try lifecycle.wake(w.session, ask: false, localOK: false)
            AgtLog.shared.info("bus: session \(w.session.prefix(8)) reopened for a message waiting in thread \(thread)")
            lifecycle.onNotify(L(format: "%@ woken up", title),
                               L(format: "A message from %@ was waiting for it in thread %@: the session resumed in a new tab.", w.author, thread),
                               nil)
        } catch {
            AgtLog.shared.info("bus: session \(w.session.prefix(8)) could not be reopened for thread \(thread): \(error)")
            lifecycle.onNotify(L(format: "%@ could not be reopened", title),
                               L(format: "A message from %@ is waiting for it in thread %@: %@", w.author, thread, "\(error)"),
                               w.session)
        }
    }
}
