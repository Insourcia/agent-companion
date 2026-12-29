import AgtCore
import ArgumentParser
import Foundation

struct MergeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "merge",
        abstract: L("Merges sessions on the same topic into a new session, in the pivot's profile and project."),
        discussion: L("""
        Without --run, shows the plan (order, cumulative context, obstacles). --run writes the merged session then compacts it.
        --trash --yes then moves the sessions other than the pivot to the Trash. The format test (--selftest) must
        have passed on the installed version of Claude Code; it starts throwaway haiku and sonnet sessions.
        """))
    @Argument(help: ArgumentHelp(L("Pivot, then the other sessions."))) var sessions: [String] = []
    @Option(name: .long, help: ArgumentHelp(L("Name of the merged session."))) var name: String?
    @Option(name: .long, help: ArgumentHelp(L("Profile of the pivot's copy, if it exists in several profiles."))) var pivotProfile: String?
    @Flag(name: [.customLong("run")], help: ArgumentHelp(L("Merge (otherwise: plan only)."))) var doRun = false
    @Flag(name: .long, help: ArgumentHelp(L("Do not compact the merged session."))) var noCompact = false
    @Option(name: .long, help: ArgumentHelp(L("Compaction instructions instead of the default ones."))) var instructions: String?
    @Flag(name: .long, help: ArgumentHelp(L("Move the sessions other than the pivot to the Trash after the merge."))) var trash = false
    @Flag(name: .long, help: ArgumentHelp(L("Confirms moving to the Trash."))) var yes = false
    @Flag(name: .long, help: ArgumentHelp(L("Runs the format test on throwaway sessions."))) var selftest = false
    @Option(name: .long, help: ArgumentHelp(L("Profile for the format test."))) var profile = "claude-2"
    @OptionGroup var opts: JSONOption

    func run() throws {
        if selftest {
            let r = daemonCallLong("sessions.merge.selftest", ["profile": .string(profile)])
            if opts.json { printJSON(r); return }
            for c in r["checks"]?.arrayValue ?? [] {
                let d = c["detail"]?.stringValue ?? ""
                print("  \(c["ok"]?.boolValue == true ? "✓" : "✗") \(c["label"]?.stringValue ?? "")" + (d.isEmpty ? "" : " — \(d)"))
            }
            let ok = r["ok"]?.boolValue == true
            print(L(format: "Claude Code %@: %@", r["version"]?.stringValue ?? "?", ok ? L("merge usable") : L("FAILED, do not merge")))
            if !ok { fail(L("format test failed"), code: Exit.error) }
            return
        }
        guard sessions.count >= 2 else { fail(L("give the pivot then at least one other session"), code: ExitCode.validationFailure.rawValue) }
        if trash && !yes { fail(L("--trash moves sessions to the Trash: add --yes"), code: ExitCode.validationFailure.rawValue) }
        let db = openReadOnly()
        let ids = sessions.map { resolveArg(db, $0) }
        var params: [String: JSONValue] = ["pivot": .string(ids[0]), "others": .array(ids.dropFirst().map { .string($0) })]
        if let name { params["name"] = .string(name) }
        if let pivotProfile { params["pivot_profile"] = .string(pivotProfile) }
        let plan = daemonCall("sessions.merge.plan", .object(params))
        if !doRun {
            if opts.json { printJSON(plan); return }
            printPlan(plan)
            return
        }
        if !opts.json { printPlan(plan) }
        params["compact"] = .bool(!noCompact)
        if let instructions { params["instructions"] = .string(instructions) }
        if trash { params["trash"] = true; params["confirm"] = true }
        let r = daemonCallLong("sessions.merge", .object(params))
        if opts.json { printJSON(r); return }
        print("\n" + L(format: "Merged session: %@\n  %@", r["session"]?.stringValue ?? "?", r["transcript"]?.stringValue ?? ""))
        for n in r["notes"]?.stringArray ?? [] { print("  · \(n)") }
        if let v = r["verification"]?.stringValue { print("\n" + L(format: "Verification (haiku, resumed without writing):\n%@", v)) }
        if r["verification_wrote"]?.boolValue == true { print("  ! " + L("the verification changed the transcript")) }
        if let n = r["snapshots"]?.intValue, n > 0 { print("  ! " + L(format: "%lld system prompt snapshot(s) written after the compaction", n)) }
        let trashed = r["trashed"]?.stringArray ?? []
        if !trashed.isEmpty { print(L(format: "Moved to the Trash: %@", trashed.map { String($0.prefix(8)) }.joined(separator: " "))) }
        print("\n" + L(format: "Resume: %@", r["resume_command"]?.stringValue ?? ""))
    }

    func printPlan(_ p: JSONValue) {
        print(L(format: "New session: profile %@, project %@", p["profile"]?.stringValue ?? "?", p["project"]?.stringValue ?? "?")
              + (p["name"]?.stringValue.map { L(format: ", named “%@”", $0) } ?? ""))
        print(L("Order (oldest activity first):"))
        for (i, s) in (p["sources"]?.arrayValue ?? []).enumerated() {
            let ctx = s["context"]?.intValue.map { L(format: "context %lld k", $0 / 1000) } ?? L("unknown context")
            let title = s["title"]?.stringValue ?? ""
            print("  \(i + 1). \(s["session"]?.stringValue?.prefix(8) ?? "?") [\(s["profile"]?.stringValue ?? "")]"
                  + (s["pivot"]?.boolValue == true ? " (pivot)" : "")
                  + " · \(s["prompts"]?.intValue ?? 0) prompts · \(ctx)" + (title.isEmpty ? "" : " · " + L(format: "“%@”", String(title.prefix(70)))))
        }
        print(L(format: "Cumulative context, at most: ~%lld k tokens", (p["cumulative_tokens"]?.intValue ?? 0) / 1000))
        if p["precompact_needed"]?.boolValue == true { print("  " + L("beyond ~850 k: the largest sources will first be compacted in a copy")) }
        for n in p["notes"]?.stringArray ?? [] { print("  · \(n)") }
        for x in p["problems"]?.stringArray ?? [] { print("  ✗ \(x)") }
        if p["selftest_ok"]?.boolValue != true {
            print("  ✗ " + L(format: "format test not yet passed on Claude Code %@: `agco merge --selftest`", p["claude_version"]?.stringValue ?? "?"))
        }
        let trash = p["to_trash"]?.stringArray ?? []
        if !trash.isEmpty { print(L(format: "With --trash: moved to the Trash after the merge: %@", trash.map { String($0.prefix(8)) }.joined(separator: " "))) }
    }
}
