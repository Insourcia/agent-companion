import AgtCore
import Foundation

/// After the watch (`agco hook rewake`) hands messages to Claude Code and acknowledges them, reads the session's
/// transcript until it shows the model received them, and puts them back in the queue when it does not
/// (`WakeDelivery`). Kept in memory: a daemon restart during the check leaves the messages marked delivered, as before.
extension Services {
    struct WakeCheck {
        let session: String
        let ids: [Int64]
        let deliveredAt: Int64
        let transcript: String
        let offset: UInt64
        let marker: String
    }

    static let wakeCheckQueue = DispatchQueue(label: "agcod.wake.checks", qos: .utility)
    /// Delays between two reads of the transcript: quick at first, when Claude Code starts the turn right away,
    /// then once a minute while the notification waits for a busy session to finish its turn.
    static let wakeCheckDelays: [TimeInterval] = [15, 30, 60]

    static func checkWakeDelivery(_ d: Daemon, _ c: WakeCheck, start: Date = Date(), attempt: Int = 0) {
        let delay = wakeCheckDelays[min(attempt, wakeCheckDelays.count - 1)]
        wakeCheckQueue.asyncAfter(deadline: .now() + delay) {
            let lines = WakeDelivery.lines(path: c.transcript, from: c.offset)
            switch WakeDelivery.verdict(lines: lines, marker: c.marker, elapsed: Date().timeIntervalSince(start)) {
            case .confirmed:
                return
            case .waiting:
                checkWakeDelivery(d, c, start: start, attempt: attempt + 1)
            case .lost:
                let n = (try? d.db.write { try WakeDelivery.requeue($0, ids: c.ids, deliveredAt: c.deliveredAt) }) ?? 0
                guard n > 0 else { return }
                AgtLog.shared.info("bus: \(n) message(s) handed to session \(c.session.prefix(8)) by its watch never reached the model: back in its queue")
                d.server.notifyChanged(["room_inbox"])
                bus?.refreshAwaiting(inboxIDs: c.ids)
            }
        }
    }
}
