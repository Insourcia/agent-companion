/// Spots the sessions their user has just closed: `/exit`, Ctrl-D, tab or window closed, terminal quit.
///
/// Fed by every live scan. A session closed from its tab may leave its process running for a while (iTerm's Undo Close,
/// see `TabWatch`): it is reported when the tab goes, not again when the process ends. A process that moved on to another
/// conversation (`/clear`, `/resume`) closed nothing: its user is still in it.
struct CloseWatch {
    /// Sessions shown in a terminal at the last scan, by process.
    private var open: [String: LiveSession] = [:]

    /// - running: every session found by the scan, tab-closed ones included.
    /// - tabClosed: processes whose tab was closed.
    /// - Returns: the sessions closed since the last scan.
    mutating func update(running: [LiveSession], tabClosed: Set<String>) -> [LiveSession] {
        let byProcess = Dictionary(running.map { (LiveService.processKey($0), $0) }, uniquingKeysWith: { a, _ in a })
        // Headless ones (`claude -p`, the Agent SDK) end with their work: nobody closes them.
        let shown = byProcess.filter { !tabClosed.contains($0.key) && $0.value.tty != nil && !$0.value.entry.isHeadless }
        let elsewhere = Set(byProcess.filter { !tabClosed.contains($0.key) }.values.map(\.entry.sessionId))
        let closed = open.filter { key, was in
            guard shown[key] == nil, !elsewhere.contains(was.entry.sessionId) else { return false }
            guard let still = byProcess[key] else { return true }
            return still.entry.sessionId == was.entry.sessionId
        }
        open = shown
        return closed.values.sorted { $0.entry.pid < $1.entry.pid }
    }
}
