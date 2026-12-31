import Foundation

/// A session sent to the background leaves two processes with the same name: the background one, which works, and the
/// one of the terminal, which only displays it and keeps the status it had. Only the first is a session to the user.
enum ParkedSessions {
    /// `live` without the terminal processes that display a background session, which takes their terminal, and without
    /// the spare processes. A background session resumed in a tab of its own keeps that tab: the parked process still names
    /// it, with a "busy" status that never ends (seen on 2026-12-31). A parked process whose background session is not
    /// running stays listed.
    static func fold(_ live: [LiveSession]) -> (live: [LiveSession], hidden: [LiveSession]) {
        var kept: [LiveSession] = [], hidden: [LiveSession] = []
        var viewers: [String: LiveSession.Viewer] = [:]
        for s in live {
            if s.entry.spare == true { hidden.append(s); continue }
            if let job = s.entry.parkedJobId, !job.isEmpty,
               let target = live.first(where: { shows($0, job: job, from: s) }) {
                hidden.append(s)
                let key = LiveService.processKey(target)
                if viewers[key] == nil { viewers[key] = .init(sessionID: s.entry.sessionId, tty: target.entry.kind == "bg" ? s.tty : nil) }
            } else {
                kept.append(s)
            }
        }
        for i in kept.indices { kept[i].viewer = viewers[LiveService.processKey(kept[i])] }
        return (kept, hidden)
    }

    private static func shows(_ t: LiveSession, job: String, from s: LiveSession) -> Bool {
        t.entry.pid != s.entry.pid && t.configDir == s.configDir && t.entry.spare != true
            && (t.entry.jobId == job || t.entry.sessionId.hasPrefix(job))
    }
}
