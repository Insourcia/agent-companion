import AgtCore
@testable import AgtLifecycle
import Foundation
import Testing

/// Scheduled wakeups read from a transcript: made-up lines, in Claude Code's format.
@Suite struct ScheduledWakeupsTests {
    let t0: Int64 = 1_795_000_000_000

    func iso(_ ms: Int64) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
    func create(_ id: String, at: Int64, next: Int64, recurring: Bool = false, durable: Bool = false) -> String {
        #"{"type":"user","timestamp":"\#(iso(at))","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_\#(id)","content":"Scheduled"}]},"toolUseResult":{"id":"\#(id)","recurring":\#(recurring),"durable":\#(durable),"nextFireAt":\#(next)}}"#
    }
    func delete(_ id: String, at: Int64) -> String {
        #"{"type":"assistant","timestamp":"\#(iso(at))","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu_d","name":"CronDelete","input":{"id":"\#(id)"}}]}}"#
    }
    func loop(_ input: String, at: Int64) -> String {
        #"{"type":"assistant","timestamp":"\#(iso(at))","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu_w","name":"ScheduleWakeup","input":\#(input)}]}}"#
    }
    func call(_ id: String, prompt: String, at: Int64) -> String {
        #"{"type":"assistant","timestamp":"\#(iso(at))","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu_\#(id)","name":"CronCreate","input":{"cron":"47 12 * * *","prompt":"\#(prompt)","recurring":false}}]}}"#
    }
    func fired(_ id: String, at: Int64) -> String {
        #"{"type":"system","subtype":"scheduled_task_fire","timestamp":"\#(iso(at))","taskId":"\#(id)","cron":"47 12 * * *","prompt":"x"}"#
    }
    func split(_ lines: [String]) -> [Substring] { lines.joined(separator: "\n").split(separator: "\n") }
    func pending(_ lines: [String], now: Int64, start: Int64 = 0) -> [String] {
        ScheduledWakeups.pending(lines: lines.joined(separator: "\n").split(separator: "\n"), now: now, processStart: start).map(\.id)
    }

    @Test func aOneShotCronIsPendingUntilItsTime() {
        let lines = [create("a1", at: t0, next: t0 + 3_600_000)]
        #expect(pending(lines, now: t0 + 60_000) == ["a1"])
        #expect(pending(lines, now: t0 + 3_600_000 + 60_000) == ["a1"], "en retard de moins de 5 min : peut encore partir")
        #expect(pending(lines, now: t0 + 3_600_000 + 600_000).isEmpty, "parti (ou perdu) depuis longtemps")
    }

    @Test func aDeletedCronIsNotPending() {
        let lines = [create("a1", at: t0, next: t0 + 3_600_000), delete("a1", at: t0 + 1000), create("b2", at: t0 + 2000, next: t0 + 7_200_000)]
        #expect(pending(lines, now: t0 + 60_000) == ["b2"], "remplacé : seul le nouveau compte")
    }

    @Test func exitStopsTheWakeupsItSaysItStops() {
        let carry = { (tasks: String, ended: String) in
            #"{"type":"attachment","timestamp":"\#(iso(t0 + 1000))","attachment":{"type":"session_cron_carry","tasks":[\#(tasks)]\#(ended)}}"#
        }
        let two = [create("a1", at: t0, next: t0 + 3_600_000), create("b2", at: t0, next: t0 + 7_200_000)]
        #expect(pending(two + [carry("", #","ended":["a1"]"#)], now: t0 + 60_000) == ["b2"], "Exit and stop tasks")
        #expect(pending(two + [carry(#"{"id":"a1"}"#, "")], now: t0 + 60_000) == ["a1", "b2"], "carried over, not stopped")
    }

    @Test func aSessionMovedToTheBackgroundLeavesItsWakeupsThere() {
        let moved = #"{"type":"continued-in","timestamp":"\#(iso(t0 + 1000))","sessionId":"s","continuedInSessionId":"t"}"#
        let lines = [create("a1", at: t0, next: t0 + 3_600_000), moved]
        #expect(pending(lines, now: t0 + 60_000).isEmpty, "the other session runs it")
        #expect(pending(lines + [create("b2", at: t0 + 2000, next: t0 + 3_600_000)], now: t0 + 60_000) == ["b2"], "scheduled since")
    }

    @Test func aRecurringCronLastsThirtyDays() {
        let lines = [create("r1", at: t0, next: t0 + 60_000, recurring: true)]
        #expect(pending(lines, now: t0 + 29 * 24 * 3_600_000) == ["r1"])
        #expect(pending(lines, now: t0 + 31 * 24 * 3_600_000).isEmpty, "expires on its own after 30 days")
    }

    @Test func aLoopWakeupAndItsStop() {
        let wake = loop(#"{"delaySeconds":1200,"prompt":"go","reason":"ci"}"#, at: t0)
        #expect(pending([wake], now: t0 + 600_000) == ["loop"])
        #expect(pending([wake], now: t0 + 1_200_000 + 600_000).isEmpty)
        #expect(pending([wake, loop(#"{"stop":true}"#, at: t0 + 1000)], now: t0 + 600_000).isEmpty, "boucle arrêtée")
    }

    @Test func unrelatedLinesAreIgnored() {
        let lines = [#"{"type":"user","message":{"role":"user","content":"parle-moi de CronCreate"}}"#, "pas du json", ""]
        #expect(pending(lines, now: t0).isEmpty)
    }

    @Test func aWakeupSurvivesAResumeMadeBeforeItsTime() {
        let start = t0 + 3_600_000
        let lines = [create("later", at: t0, next: start + 600_000), create("lost", at: t0, next: start - 1000),
                     create("disk", at: t0, next: start - 1000, durable: true), loop(#"{"delaySeconds":3600,"prompt":"go"}"#, at: t0 + 60_000)]
        #expect(pending(lines, now: start + 60_000, start: start) == ["later", "disk"],
                "due before the resume: dropped by Claude Code, except a durable one; a /loop never comes back")
        #expect(pending(lines, now: start - 60_000, start: t0 - 1000) == ["later", "lost", "disk", "loop"], "same process")
    }

    @Test func aOneShotThatRanIsNotPendingAndARecurringOneStays() {
        let lines = [create("a1", at: t0, next: t0 + 60_000), create("r1", at: t0, next: t0 + 60_000, recurring: true),
                     fired("a1", at: t0 + 60_000), fired("r1", at: t0 + 60_000)]
        #expect(pending(lines, now: t0 + 90_000) == ["r1"])
    }

    @Test func aMissedWakeupComesWithItsPrompt() {
        let due = t0 + 3_600_000
        let lines = split([call("a1", prompt: "check the pipeline", at: t0), create("a1", at: t0, next: due),
                           create("b2", at: t0, next: due + 3_600_000), create("old", at: t0, next: t0 + 1000),
                           create("r1", at: t0, next: due, recurring: true)])
        func missed(from: Int64, start: Int64, now: Int64) -> [ScheduledWakeups.Wakeup] {
            ScheduledWakeups.missed(lines: lines, from: from, processStart: start, now: now)
        }
        // Resumed after the time: lost at once.
        let late = missed(from: t0 + 60_000, start: due + 600_000, now: due + 660_000)
        #expect(late.map(\.id) == ["a1"] && late.first?.prompt == "check the pipeline")
        // Resumed before: Claude Code gets five minutes to run it.
        #expect(missed(from: t0 + 60_000, start: due - 120_000, now: due + 60_000).isEmpty)
        #expect(missed(from: t0 + 60_000, start: due - 120_000, now: due + ScheduledWake.confirmMs).map(\.id) == ["a1"])
        // It ran, or was cancelled.
        for end in [fired("a1", at: due), delete("a1", at: due - 1000)] {
            #expect(ScheduledWakeups.missed(lines: lines + split([end]), from: t0 + 60_000, processStart: due - 120_000, now: due + 600_000).isEmpty)
        }
    }

    @Test func theNextWakeupIsReadFromTheTranscript() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agco-wake-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let lines = [create("b2", at: t0, next: t0 + 7_200_000), create("a1", at: t0, next: t0 + 3_600_000),
                     create("r1", at: t0, next: t0 + 60_000, recurring: true), loop(#"{"delaySeconds":600,"prompt":"go"}"#, at: t0)]
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        #expect(ScheduledWakeups.next(transcript: file.path, now: t0 + 1000) == t0 + 3_600_000, "the closest one-shot, never the others")
        #expect(ScheduledWakeups.next(transcript: file.path, now: t0 + 3_700_000) == t0 + 7_200_000)
        #expect(ScheduledWakeups.next(transcript: file.path, now: t0 + 7_300_000) == nil)
        #expect(ScheduledWakeups.next(transcript: "/nowhere.jsonl", now: t0) == nil)
    }

    @Test func automaticSleepLeavesOnlyDistantOneShots() {
        func keep(_ lines: [String], canReopen: Bool = true) -> Bool {
            ScheduledWakeups.keepAwake(ScheduledWakeups.pending(lines: split(lines), now: t0), now: t0, canReopen: canReopen)
        }
        let distant = create("a1", at: t0, next: t0 + 2 * 3_600_000)
        #expect(!keep([]) && !keep([distant]))
        #expect(keep([distant], canReopen: false), "no terminal to reopen it in")
        #expect(keep([distant, create("b2", at: t0, next: t0 + 1_800_000)]), "less than an hour away")
        #expect(keep([create("r1", at: t0, next: t0 + 2 * 3_600_000, recurring: true)]))
        #expect(keep([create("d1", at: t0, next: t0 + 2 * 3_600_000, durable: true)]))
        #expect(keep([loop(#"{"delaySeconds":3600,"prompt":"go"}"#, at: t0)]))
    }
}

/// The byte search keeps exactly the lines a line-by-line read would keep, in order.
@Suite struct WakeupLinesTests {
    @Test func keepsOnlyWakeupLinesInFileOrder() {
        let lines = [
            #"{"type":"user","message":{"content":"bonjour"}}"#,
            #"{"message":{"content":[{"type":"tool_use","name":"CronCreate","input":{"cron":"5 14 * * *"}}]}}"#,
            #"{"type":"assistant","message":{"content":"rien"}}"#,
            #"{"toolUseResult":{"id":"a1","nextFireAt":1795400000000,"recurring":false}}"#,
            #"{"message":{"content":[{"type":"tool_use","name":"ScheduleWakeup","input":{"delaySeconds":1200}}]}}"#,
            #"{"message":{"content":[{"type":"tool_use","name":"CronDelete","input":{"id":"a1"}}]}}"#,
            #"{"type":"user","message":{"content":"fin"}}"#,
        ]
        let data = Data(lines.joined(separator: "\n").utf8)
        let expected = lines.filter { l in ScheduledWakeups.markers.contains { l.contains($0) } }
        #expect(ScheduledWakeups.wakeupLines(data).map(String.init) == expected)
        #expect(ScheduledWakeups.wakeupLines(Data()).isEmpty)
    }
}
