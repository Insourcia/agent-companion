import AgtCore
@testable import AgtLive
import Foundation
import Testing

/// 24/11: a stuck `AEDeterminePermissionToAutomateTarget` froze the reading, then the whole daemon; and a wakeup
/// was waiting behind the iTerm tab list. Neither must wait on a terminal anymore.
@Suite struct ITermBlockingTests {
    /// Check that only answers after `delay` seconds.
    static func slowITerm(delay: TimeInterval, answer: ITerm.Permission = .granted) -> ITerm {
        let t = ITerm()
        t.runningOverride = true
        t.probe = { _ in Thread.sleep(forTimeInterval: delay); return answer }
        return t
    }

    static func elapsed(_ f: () -> Void) -> TimeInterval {
        let start = Date(); f(); return Date().timeIntervalSince(start)
    }

    @Test func aStuckPermissionCheckIsBoundedThenCached() throws {
        let t = Self.slowITerm(delay: 4)
        var first: ITerm.Permission = .granted
        #expect(Self.elapsed { first = t.permission() } < 3)
        #expect(first == .unknown)
        // While the check is in progress, the answer is immediate (last known state).
        var second: ITerm.Permission = .granted
        #expect(Self.elapsed { second = t.permission() } < 0.5)
        #expect(second == .unknown)
        // The result that arrived late is used afterwards, without checking again.
        Thread.sleep(forTimeInterval: 4)
        var third: ITerm.Permission = .unknown
        #expect(Self.elapsed { third = t.permission() } < 0.5)
        #expect(third == .granted)
    }

    @Test func aStuckCheckLeavesTheTabListUnchanged() throws {
        let t = Self.slowITerm(delay: 4)
        #expect(t.sessionsIfAllowed() == nil)   // unreadable for now, not "no tab"
        let closed = ITerm(); closed.runningOverride = false
        #expect(closed.sessionsIfAllowed() == [])
    }

    @Test func refreshNowDoesNotWaitForTheTerminal() throws {
        let sb = try LSandbox()
        let live = sb.lifecycle.live
        live.iterm = Self.slowITerm(delay: 5)
        #expect(Self.elapsed { _ = live.refreshNow() } < 1.5)
        // A second request while the tab list is still waiting on the terminal.
        #expect(Self.elapsed { _ = live.refreshNow() } < 1.5)
    }
}
