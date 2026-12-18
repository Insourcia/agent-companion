import AgtCore
@testable import AgtQuota
import Testing

struct LimitGuardTests {
    let now: Int64 = 1_800_000_000_000
    let minute: Int64 = 60_000

    func window(_ w: String, _ used: Double, resetIn minutes: Int64) -> QuotaWindow {
        QuotaWindow(window: w, utilization: used, resetsAt: now + minutes * minute)
    }

    @Test func asksOnlyWhenThePaceRunsOutBeforeTheReset() throws {
        // 92% after 4 h of a 5-hour window: at 23% an hour, the last 8% last about 21 minutes, the reset is in 60.
        let a = try #require(LimitGuard.alert(windows: [window("five_hour", 92, resetIn: 60)], readAt: now, percent: 90, now: now))
        #expect(a.window == "five_hour" && a.used == 92)
        let out = try #require(a.runsOutAt)
        #expect(out > now && out < now + 60 * minute)
        // 91% with 20 minutes left: at that pace the window holds until the reset.
        #expect(LimitGuard.alert(windows: [window("five_hour", 91, resetIn: 20)], readAt: now, percent: 90, now: now) == nil)
        // Under the threshold, whatever the pace; a lower threshold catches it.
        #expect(LimitGuard.alert(windows: [window("five_hour", 85, resetIn: 60)], readAt: now, percent: 90, now: now) == nil)
        #expect(LimitGuard.alert(windows: [window("five_hour", 85, resetIn: 60)], readAt: now, percent: 80, now: now) != nil)
    }

    @Test func aResetCloseByCallsForNothingAndTheMostUsedWindowWins() throws {
        // The limit lifts in 5 minutes: wrapping up would cost more than waiting.
        #expect(LimitGuard.alert(windows: [window("five_hour", 99, resetIn: 5)], readAt: now, percent: 90, now: now) == nil)
        let both = [window("five_hour", 92, resetIn: 60), window("seven_day", 95, resetIn: 24 * 60)]
        #expect(try #require(LimitGuard.alert(windows: both, readAt: now, percent: 90, now: now)).window == "seven_day")
    }

    @Test func theRequestStatesTheFactsBeforeAskingAnything() {
        let a = LimitGuard.Alert(window: "five_hour", used: 91.6, resetsAt: now + 60 * minute, runsOutAt: nil)
        let text = LimitGuard.request(a, now: now)
        // Facts and their source first: an instruction with no reason reads as an injection to the model.
        #expect(text.hasPrefix("USAGE NOTICE from Agent Companion"))
        #expect(text.contains("92% of its 5-hour limit"))
        // Meant for the agent and the turn in progress: not to be repeated to the user, nor carried into later turns.
        #expect(text.contains("do not mention them or the limit in your replies"))
        #expect(text.contains("It only concerns the turn in progress"))
        #expect(!text.contains("runs out around"))
        let soon = LimitGuard.Alert(window: "seven_day", used: 96, resetsAt: now + 10 * 60 * minute, runsOutAt: now + 5 * 60 * minute)
        #expect(LimitGuard.request(soon, now: now).contains("At the current pace it runs out around"))
        #expect(LimitGuard.key(session: "s1", a) == "s1|five_hour|\(now + 60 * minute)")
    }
}
