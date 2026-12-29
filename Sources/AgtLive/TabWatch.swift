import Foundation

/// Spots sessions whose terminal tab was closed while their process keeps running.
///
/// iTerm keeps a closed session alive for `Session Close Undo Timeout` (10 minutes on the author's Mac) so that
/// Edit > Undo Close can bring it back, so the process outlives its tab by that long. Such a session would be
/// listed as live all that time although nobody can reach it.
///
/// A session counts as closed once its terminal reports, in two consecutive complete reads, no tab for a tty where
/// a tab was seen before. Both conditions matter: a session that was never seen in a tab (another terminal, tmux,
/// an IDE) is never closed, and one missed read (a window that failed to list) does not close anything. If the tab
/// comes back (undo), the session is live again.
struct TabWatch {
    /// Complete reads that must lack the tab before the session counts as closed.
    static let confirmations = 2

    private struct Entry { var kind: TerminalKind; var misses: Int }
    private var tracked: [String: Entry] = [:]
    private(set) var closed: Set<String> = []

    /// - sessions: the live sessions, as (process key, tty).
    /// - reads: the tty of every tab, per terminal whose list was read completely. A terminal that could not be read
    ///   (permission denied, script failed or too slow) is absent: its sessions keep their state.
    /// - Returns: whether some session lost its tab in this read without being confirmed yet, so that the caller
    ///   rereads soon instead of waiting for the next periodic read.
    mutating func update(sessions: [(key: String, tty: String?)], reads: [TerminalKind: Set<String>]) -> Bool {
        var pending = false
        var alive = Set<String>()
        for s in sessions {
            alive.insert(s.key)
            guard let tty = s.tty else { continue }
            if let kind = reads.first(where: { $0.value.contains(tty) })?.key {
                tracked[s.key] = Entry(kind: kind, misses: 0)
                closed.remove(s.key)
            } else if var e = tracked[s.key], let list = reads[e.kind], !list.contains(tty) {
                e.misses += 1
                tracked[s.key] = e
                if e.misses >= Self.confirmations { closed.insert(s.key) } else { pending = true }
            }
        }
        tracked = tracked.filter { alive.contains($0.key) }
        closed = closed.filter { alive.contains($0) }
        return pending
    }

    /// The terminal itself reported these sessions' tab closed (iTerm2's API): no confirming read needed. A later
    /// read that shows the tab again (Undo Close) makes them live again, as in `update`.
    mutating func markClosed(_ keys: [String], kind: TerminalKind) {
        for k in keys {
            tracked[k] = Entry(kind: kind, misses: Self.confirmations)
            closed.insert(k)
        }
    }
}
