@testable import AgtLifecycle
import Foundation
import Testing

/// Réveils programmés lus dans un transcript : lignes inventées, au format de Claude Code.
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

    @Test func aRecurringCronLastsSevenDays() {
        let lines = [create("r1", at: t0, next: t0 + 60_000, recurring: true)]
        #expect(pending(lines, now: t0 + 6 * 24 * 3_600_000) == ["r1"])
        #expect(pending(lines, now: t0 + 8 * 24 * 3_600_000).isEmpty, "expiré seul au bout de 7 jours")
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

    @Test func aSessionOnlyCronDiesWithItsProcess() {
        let lines = [create("old", at: t0, next: t0 + 60_000, recurring: true), create("disk", at: t0, next: t0 + 60_000, recurring: true, durable: true),
                     create("new", at: t0 + 7_200_000, next: t0 + 9_000_000)]
        #expect(pending(lines, now: t0 + 7_300_000, start: t0 + 3_600_000) == ["disk", "new"],
                "redémarrée après la création de « old » : seul un réveil durable survit")
    }
}

/// La recherche par octets garde exactement les lignes qu'une lecture ligne par ligne retiendrait, dans l'ordre.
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
