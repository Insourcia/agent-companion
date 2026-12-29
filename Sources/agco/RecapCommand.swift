import AgtCore
import ArgumentParser
import Foundation

/// `agco recap`: what Agent Companion did over the last seven days (sessions put to sleep and woken up, leftover
/// processes stopped, memory freed). Numbers only, from the daemon.
struct RecapCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "recap",
        abstract: L("This week: sessions put to sleep, leftover processes stopped and memory freed over the last 7 days."),
        discussion: L("The image to share is made in the app: Performance › This week › Share image…"))
    @OptionGroup var opts: JSONOption

    func run() throws {
        let raw = daemonCall("recap.weekly")
        if opts.json { printJSON(raw); return }
        guard let r = try? raw.decode(WeeklyRecap.self) else { fail(L("unexpected answer from the daemon"), code: Exit.error) }
        print(RecapCommand.render(r))
    }

    static func render(_ r: WeeklyRecap) -> String {
        var out = [L(format: "This week (%@)", r.dateRange())]
        if let note = r.partialNote { out.append(note) }
        if r.isEmpty {
            out.append(L("Nothing put to sleep or stopped over the last 7 days."))
            return out.joined(separator: "\n")
        }
        let width = r.lines.map(\.label.count).max() ?? 0
        for l in r.lines {
            out.append("  " + l.label.padding(toLength: width + 2, withPad: " ", startingAt: 0) + l.value
                       + (l.detail.map { "  (\($0))" } ?? ""))
        }
        return out.joined(separator: "\n")
    }
}
