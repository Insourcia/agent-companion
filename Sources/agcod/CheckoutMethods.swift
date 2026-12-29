import AgtCore
import AgtLive
import Foundation
import GRDB

/// Live sessions editing the same checkout (`SharedCheckout`). Recomputed from the live snapshot at most every
/// 30 s, on its own queue: the index gives the edits, git runs only in a checkout that two sessions edited.
/// A new overlap is notified once; the app reads the list with `checkouts.shared`.
final class CheckoutWatch: @unchecked Sendable {
    static let interval: TimeInterval = 30
    /// The same sessions in the same checkout are notified again only after this long.
    static let renotifyAfter: Int64 = 6 * 3600 * 1000
    /// Folders are rarely moved: the cache of checkout roots is dropped after this long.
    static let cacheLife: TimeInterval = 600

    private let queue = DispatchQueue(label: "agcod.checkouts")
    private let lock = NSLock()
    private var current: [SharedCheckout] = []
    private var lastRun = Date.distantPast
    private var running = false
    // Only touched on `queue`.
    private var notified: [String: Int64] = [:]
    private var roots: [String: String?] = [:]
    private var rootsAt = Date()

    var shared: [SharedCheckout] { lock.withLock { current } }

    func update(_ d: Daemon, live: [String]) {
        let go = lock.withLock { () -> Bool in
            guard !running, Date().timeIntervalSince(lastRun) >= Self.interval else { return false }
            running = true
            lastRun = Date()
            return true
        }
        guard go else { return }
        queue.async { [self] in
            let found = compute(d, live: live)
            let changed = lock.withLock { () -> Bool in
                running = false
                guard found != current else { return false }
                current = found
                return true
            }
            guard changed else { return }
            d.server.notifyChanged(["shared_checkouts"])
            let now = nowMs()
            notified = notified.filter { now - $0.value < Self.renotifyAfter }
            for c in found where notified[c.key] == nil {
                notified[c.key] = now
                if d.setting(SharedCheckout.notifyKey, as: Bool.self) ?? true { Services.notifySharedCheckout(d, c) }
            }
        }
    }

    private func compute(_ d: Daemon, live: [String]) -> [SharedCheckout] {
        let now = nowMs()
        guard live.count >= 2,
              let edits = try? d.db.read({ try SharedCheckout.edits($0, sessions: live, since: now - SharedCheckout.window) })
        else { return [] }
        if Date().timeIntervalSince(rootsAt) > Self.cacheLife { roots = [:]; rootsAt = Date() }
        var cache = roots
        let overlaps = SharedCheckout.overlaps(edits) { SharedCheckout.root(of: $0, cache: &cache) }
        roots = cache
        return overlaps.keys.sorted().compactMap { root in
            let st = SharedCheckout.status(of: root)
            return SharedCheckout.build(root: root, branch: st?.branch, sessions: overlaps[root] ?? [:], dirty: st?.dirty)
        }
    }
}

extension Services {
    nonisolated(unsafe) static let checkouts = CheckoutWatch()

    static func registerCheckoutMethods(_ d: Daemon) {
        d.server.register("checkouts.shared") { _ in try JSONValue.from(checkouts.shared) }
    }

    /// "Two sessions are editing agent-companion": a click opens the card of the session that edited last.
    static func notifySharedCheckout(_ d: Daemon, _ c: SharedCheckout) {
        let names = c.members.map { m in
            "“" + ((try? d.db.read { try Queries.summary($0, id: m.session)?.title }) ?? nil ?? String(m.session.prefix(8))) + "”"
        }
        let repo = (c.root as NSString).lastPathComponent
        let title = c.members.count == 2 ? L(format: "Two sessions are editing %@", repo)
                                         : L(format: "%lld sessions are editing %@", Int64(c.members.count), repo)
        let list = names.count > 1 ? L(format: "%@ and %@", names.dropLast().joined(separator: ", "), names.last ?? "") : names.joined()
        let body = L(format: "%@ changed files in the same checkout. A commit or a stash from one can take the other's uncommitted changes.", list)
        AgtLog.shared.info("checkout partagé : \(c.root) (\(c.members.map { String($0.session.prefix(8)) }.joined(separator: ", ")))")
        guard d.server.hasSubscribers else { return }
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body),
                                                           "session": .string(c.members.first?.session ?? "")]))
    }
}
