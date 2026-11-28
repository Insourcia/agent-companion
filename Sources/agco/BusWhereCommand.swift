import AgtCore
import ArgumentParser
import Foundation
import GRDB

/// `agco bus where`: which session on this Mac holds a thread, what has already been sent, and how to resume it
/// (gap 110, equivalent of `agent-bus-where.sh`). Read-only.
struct BusWhereCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "where",
        abstract: L("Where a thread is handled on this Mac: the session holding it, replies already sent, a brief to resume it."),
        discussion: L("""
        Finds the thread by its name, an excerpt of its text (--grep) or its sender (--from). With no criterion: the latest
        threads where someone wrote to this Mac. Nothing is changed.

        The #xxxxxxxx tag of a received message designates the sender's session, on their Mac, not a session here. The
        traces read here, from the most reliable to the weakest: thread claim, message delivered to a session, reply
        sent from a session, then the correspondent's repo (a lead only).

        Verdict:
          ALIVE      an open session holds the thread: reply there, nowhere else (agco bus go <thread>).
          RESUME     the session holding the thread is closed: reopen it (agco bus go <thread>).
          ORPHAN     no reliable trace: new session in the right repo, with the brief (--brief).
        """))
    @Argument(help: ArgumentHelp(L("Thread, or the start of its name (#xxxxxxxx or xxxxxxxx)."))) var thread: String?
    @Option(name: .long, help: ArgumentHelp(L("Excerpt of the text of a message in the thread."))) var grep: String?
    @Option(name: .long, help: ArgumentHelp(L("Sender (identity, or identity@repo)."))) var from: String?
    @Option(name: .long, help: ArgumentHelp(L("Bus (absent: all active buses)."))) var bus: String?
    @Option(name: .long, help: ArgumentHelp(L("Maximum number of threads."))) var limit = 5
    @Option(name: .long, help: ArgumentHelp(L("Received messages included in the brief."))) var last = 3
    @Flag(name: .long, help: ArgumentHelp(L("Show the brief to paste into the session that resumes the thread."))) var brief = false
    @OptionGroup var opts: JSONOption

    struct Item: Encodable {
        var report: BusWhere.Report
        var brief: String
    }

    func run() throws {
        let buses = (daemonCall("bus.status")["buses"]?.arrayValue ?? [])
            .filter { bus == nil ? $0["enabled"]?.boolValue == true : $0["bus"]?.stringValue == bus }
            .compactMap { b -> (String, String)? in
                guard let name = b["bus"]?.stringValue, let id = b["identity"]?.stringValue, !id.isEmpty else { return nil }
                return (name, id)
            }
        if buses.isEmpty { fail(bus.map { L(format: "unknown bus %@", $0) } ?? L("no active bus: agco bus status"), code: Exit.notFound) }
        let db = openReadOnly()
        let items: [Item] = try db.read { db in
            var out: [Item] = []
            for (name, identity) in buses {
                for t in try BusWhere.threads(db, bus: name, identity: identity, thread: thread, grep: grep, from: from, limit: limit) {
                    let r = try BusWhere.report(db, bus: name, identity: identity, thread: t, last: last)
                    out.append(Item(report: r, brief: BusWhere.brief(r)))
                }
            }
            return Array(out.sorted { ($0.report.received.last?.ts ?? 0) > ($1.report.received.last?.ts ?? 0) }.prefix(limit))
        }
        if opts.json { emitJSON("threads", items); return }
        if items.isEmpty { fail(bus.map { L(format: "no thread matches on bus %@", $0) } ?? L("no thread matches on the active buses"), code: Exit.notFound) }
        for (n, i) in items.enumerated() {
            if n > 0 { print("") }
            print(Self.render(i.report))
            if brief || items.count == 1 && i.report.verdict == .orphan, !i.brief.isEmpty {
                print("\n── " + L("brief to paste into the session that resumes the thread") + " ──")
                print(i.brief)
            }
        }
    }

    static func render(_ r: BusWhere.Report) -> String {
        let home = NSHomeDirectory()
        func short(_ s: String) -> String { String(s.prefix(8)) }
        func path(_ p: String?) -> String {
            guard let p else { return "?" }
            return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
        }
        func line(_ t: String) -> String {
            let first = t.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            return first.count > 100 ? String(first.prefix(99)) + "…" : first
        }
        var out = ["#\(r.thread)  \(r.bus)\(r.scope.map { " [\($0)]" } ?? "")  \(r.verdict.label)"]
        if let m = r.received.last { out.append("  " + L(format: "received %@  %@: %@", formatAgo(m.ts), m.name, line(m.text))) }
        if let m = r.replies.last {
            out.append("  " + L(format: "replied  %@  %@", formatAgo(m.ts), line(m.text)) + (r.answered ? "" : "  " + L("(before the last message)")))
        } else {
            out.append("  " + L("replied  nothing from this Mac"))
        }
        let shown = 5
        for c in r.candidates.prefix(shown) {
            let state = c.live ? L("live") : L("ended")
            out.append("  \(c.source.label.padding(toLength: 11, withPad: " ", startingAt: 0)) \(short(c.session))  \(state)  \(path(c.cwd))"
                       + (c.proven ? "" : "  " + L("(lead)")))
        }
        if r.candidates.count > shown { out.append("  … " + L(format: "%lld other traces (--json for all)", r.candidates.count - shown)) }
        switch r.verdict {
        case .alive: out.append("  → " + L(format: "go there, reply from there only: agco bus go %@", r.thread))
        case .resume: out.append("  → " + L(format: "reopen session %@: agco bus go %@", short(r.session ?? ""), r.thread))
        case .orphan: out.append("  → " + L(format: "new session in the right repo, with the brief: agco bus where %@ --brief", r.thread))
        }
        return out.joined(separator: "\n")
    }
}
