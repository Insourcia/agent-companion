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
        handCitedThreads(d)
        guard let due = try? d.db.read({ try BusDelivery.wakeups($0, now: nowMs()) }) else { return }
        for w in due.filter({ busWoken[$0.session] != $0.newest }).prefix(busWakesPerPass) {
            busWoken[w.session] = w.newest
            wakeForBus(w)
        }
    }

    /// Threads routed before a citation inside a message counted, given to the session they cite
    /// (`BusDelivery.citedHandovers`). A read at every pass, a write only when a thread moves: a handed thread is never
    /// considered again, and the peer buses, configured a moment after a restart, are covered at the next pass. Run
    /// before the wakeups, so that a closed session handed a thread is reopened in the same pass.
    static func handCitedThreads(_ d: Daemon) {
        guard let svc = bus else { return }
        for c in svc.activeConfigs() where c.isTeamChannel {
            guard let due = try? d.db.read({ try BusDelivery.citedHandovers($0, bus: c.name, identity: c.identity) }), !due.isEmpty
            else { continue }
            for h in due {
                do {
                    let n = try d.db.write { try BusDelivery.hand($0, bus: c.name, identity: c.identity, thread: h.thread, to: h.to, why: h.why) }
                    AgtLog.shared.info("space: thread #\(h.thread) handed to \(h.to.prefix(8)), the session its first message cites (it had gone to \(h.from.prefix(8))), \(n) message(s) put in its queue")
                } catch {
                    AgtLog.shared.info("space: thread #\(h.thread) could not be handed to \(h.to.prefix(8)): \(error)")
                }
            }
            d.server.notifyChanged(["bus_threads", "room_inbox"])
        }
    }

    static func wakeForBus(_ w: BusDelivery.Wakeup) {
        let title = (try? lifecycle.target(w.session))?.title ?? String(w.session.prefix(8))
        let thread = w.room.split(separator: " ").last.map(String.init) ?? w.room
        do {
            _ = try lifecycle.wake(w.session, ask: false, localOK: false)
            AgtLog.shared.info("bus: session \(w.session.prefix(8)) reopened for a message waiting in thread \(thread)")
            notifyResume(L(format: "%@ woken up", title),
                               L(format: "A message from %@ was waiting for it in thread %@: the session resumed in a new tab.", w.author, thread),
                               nil)
        } catch {
            AgtLog.shared.info("bus: session \(w.session.prefix(8)) could not be reopened for thread \(thread): \(error)")
            notifyResume(L(format: "%@ could not be reopened", title),
                               L(format: "A message from %@ is waiting for it in thread %@: %@", w.author, thread, "\(error)"),
                               w.session)
        }
    }
}
