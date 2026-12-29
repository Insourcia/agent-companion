@testable import AgtLive
import Testing

private typealias S = (key: String, tty: String?)

@Test func sessionNeverSeenInATabIsNeverClosed() {
    // Another terminal, tmux or an IDE: no tab of iTerm or Terminal ever carries its tty.
    var w = TabWatch()
    let s: [S] = [("1:10", "/dev/ttys001")]
    for _ in 0..<5 { _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys009"]]) }
    #expect(w.closed.isEmpty)
}

@Test func closedOnlyAfterTwoCompleteReadsWithoutTheTab() {
    var w = TabWatch()
    let s: [S] = [("1:10", "/dev/ttys001")]
    let seen = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    #expect(!seen)
    // First read without the tab: not confirmed yet, the caller is asked to read again soon.
    let first = w.update(sessions: s, reads: [.iterm: []])
    #expect(first)
    #expect(w.closed.isEmpty)
    let second = w.update(sessions: s, reads: [.iterm: []])
    #expect(!second)
    #expect(w.closed == ["1:10"])
}

@Test func aTabThatComesBackReopensTheSession() {
    // Edit > Undo Close in iTerm.
    var w = TabWatch()
    let s: [S] = [("1:10", "/dev/ttys001")]
    _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    _ = w.update(sessions: s, reads: [.iterm: []])
    _ = w.update(sessions: s, reads: [.iterm: []])
    #expect(w.closed == ["1:10"])
    _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    #expect(w.closed.isEmpty)
}

@Test func aSingleMissedReadDoesNotCloseAndResetsTheCount() {
    // A window that failed to list once (the script skips it), then lists again.
    var w = TabWatch()
    let s: [S] = [("1:10", "/dev/ttys001")]
    _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    _ = w.update(sessions: s, reads: [.iterm: []])
    _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    _ = w.update(sessions: s, reads: [.iterm: []])
    #expect(w.closed.isEmpty)
}

@Test func anUnreadTerminalKeepsTheStateOfItsSessions() {
    // Permission denied or script too slow: the terminal is absent from `reads`, nothing is learned.
    var w = TabWatch()
    let s: [S] = [("1:10", "/dev/ttys001")]
    _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    for _ in 0..<5 { _ = w.update(sessions: s, reads: [:]) }
    #expect(w.closed.isEmpty)
    // The other terminal's list says nothing about a tab seen in iTerm.
    for _ in 0..<5 { _ = w.update(sessions: s, reads: [.terminal: []]) }
    #expect(w.closed.isEmpty)
}

@Test func anExitedProcessIsForgotten() {
    var w = TabWatch()
    let s: [S] = [("1:10", "/dev/ttys001")]
    _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    _ = w.update(sessions: s, reads: [.iterm: []])
    _ = w.update(sessions: s, reads: [.iterm: []])
    #expect(w.closed == ["1:10"])
    _ = w.update(sessions: [], reads: [.iterm: []])
    #expect(w.closed.isEmpty)
    // A new process reusing the tty is a new key and starts from scratch.
    let again: [S] = [("2:20", "/dev/ttys001")]
    for _ in 0..<3 { _ = w.update(sessions: again, reads: [.iterm: []]) }
    #expect(w.closed.isEmpty)
}

@Test func sessionsWithoutTTYAreIgnored() {
    var w = TabWatch()
    let s: [S] = [("1:10", nil)]
    for _ in 0..<3 { _ = w.update(sessions: s, reads: [.iterm: []]) }
    #expect(w.closed.isEmpty)
}

@Test func closedAtOnceWhenTheTerminalReportsIt() {
    // iTerm2's layout no longer has the tab: no confirming read, even though iTerm keeps the process for Undo Close.
    var w = TabWatch()
    let s: [S] = [("1:10", "/dev/ttys001")]
    _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    w.markClosed(["1:10"], kind: .iterm)
    #expect(w.closed == ["1:10"])
    // Later reads without the tab keep it closed; Undo Close brings it back.
    _ = w.update(sessions: s, reads: [.iterm: []])
    #expect(w.closed == ["1:10"])
    _ = w.update(sessions: s, reads: [.iterm: ["/dev/ttys001"]])
    #expect(w.closed.isEmpty)
}
