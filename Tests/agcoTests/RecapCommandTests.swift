@testable import agco
import AgtCore
import ArgumentParser
import Testing

/// `agco recap`: parses, and prints every number of the week.
@Suite struct RecapCommandTests {
    @Test func parsesAndRenders() throws {
        let c = try AgtCommand.parseAsRoot(["recap", "--json"])
        #expect((c as? RecapCommand)?.opts.json == true)
        var r = WeeklyRecap(from: 0, to: WeeklyRecap.window)
        #expect(RecapCommand.render(r).contains(L("Nothing put to sleep or stopped over the last 7 days.")))
        r.sleeps = 3; r.sleeps_manual = 1; r.sleeps_auto = 2; r.wakes = 2; r.leftover_stops = 1; r.leftover_processes = 4
        let text = RecapCommand.render(r)
        for l in r.lines { #expect(text.contains(l.label) && text.contains(l.value)) }
        #expect(text.contains(L(format: "%lld by hand, %lld automatically", Int64(1), Int64(2))))
    }
}
