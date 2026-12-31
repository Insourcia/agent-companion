import AgtCore
import ArgumentParser
import Foundation

struct EffortCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "effort",
        abstract: L("Change the effort of open sessions in their iTerm tab, without restarting them, to spare a quota."),
        discussion: L("Only these sessions change, the default effort of the profile stays the same. Without a level, lists the open sessions and their effort."))
    @Argument(help: ArgumentHelp(L("low, medium, high, xhigh or max."))) var level: String?
    @Argument(help: ArgumentHelp(L("Sessions (IDs or prefixes)."))) var sessions: [String] = []
    @Option(name: .long, help: ArgumentHelp(L("Only the sessions of this profile."))) var profile: String?
    @Flag(name: .long, help: ArgumentHelp(L("Every open session above this level."))) var all = false
    @Flag(name: .long, help: ArgumentHelp(L("Put back the effort that the sessions lowered from here had."))) var restore = false
    @Flag(name: .long, help: ArgumentHelp(L("Also for the turns in progress: sends them “Continue.”, so that they take the new level at their next step."))) var now = false
    @OptionGroup var opts: JSONOption

    func validate() throws {
        if let level, EffortLevel.rank(level) < 0 { throw ValidationError(L(format: "effort expected: %@", EffortLevel.order.joined(separator: ", "))) }
        if restore, level != nil { throw ValidationError(L("--restore takes no level")) }
    }

    func run() throws {
        let plan = daemonCall("sessions.effort_plan", profile.map { ["profile": .string($0)] } ?? [:])
        let items = plan["items"]?.arrayValue ?? []
        if level == nil && !restore {
            if opts.json { printJSON(plan); return }
            for i in items {
                let was = i["previous"]?.stringValue.map { " " + L(format: "(was %@)", $0) } ?? ""
                let effort = (i["effort"]?.stringValue ?? "—").padding(toLength: 6, withPad: " ", startingAt: 0)
                print("\(String(i["id"]?.stringValue?.prefix(8) ?? "?"))  \(effort)  \(switchStateLabel(i["state"]?.stringValue ?? ""))  \(i["title"]?.stringValue ?? "")\(was)")
            }
            return
        }
        var ids = sessions
        if restore {
            ids = items.filter { $0["previous"]?.stringValue != nil }.compactMap { $0["id"]?.stringValue }
        } else if all {
            ids += items.filter { $0["caution"]?.stringValue == nil && EffortLevel.rank($0["effort"]?.stringValue) > EffortLevel.rank(level) }
                .compactMap { $0["id"]?.stringValue }
        } else if ids.isEmpty {
            fail(L("specify sessions or --all"), code: ExitCode.validationFailure.rawValue)
        }
        guard !ids.isEmpty else { print(L("No session to change.")); return }
        var p: [String: JSONValue] = ["ids": .array(ids.map { .string($0) }), "now": .bool(now), "local_ok": true]
        if let level { p["level"] = .string(level) } else { p["restore"] = true }
        _ = daemonCall("sessions.effort", .object(p))
        var shown = 0
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            let st = daemonCall("sessions.effort_status", [:])
            let done = st["items"]?.arrayValue ?? []
            if !opts.json {
                for i in done.dropFirst(shown) {
                    let detail = i["detail"]?.stringValue.map { " (\($0))" } ?? ""
                    print("\(String(i["id"]?.stringValue?.prefix(8) ?? "?"))  \(Self.label(i["outcome"]?.stringValue ?? ""))\(detail)  \(i["title"]?.stringValue ?? "")")
                }
            }
            shown = done.count
            if st["running"]?.boolValue != true {
                if opts.json { printJSON(st) }
                break
            }
        }
    }

    static func label(_ s: String) -> String {
        switch s {
        case "changed": return L("effort changed")
        case "changed_now": return L("effort changed, turn in progress included")
        case "changed_after_turn": return L("effort changed, from the next message")
        case "already": return L("already on this effort")
        case "skipped": return L("left in place")
        default: return L("failed")
        }
    }
}
