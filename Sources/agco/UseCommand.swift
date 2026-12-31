import AgtCore
import ArgumentParser
import Foundation

struct UseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "use",
        abstract: L("Account, model and effort in use at the moment, for new sessions and resumed ones."),
        discussion: L("Without an option, shows them. “auto” gives one back to Claude Code or to the session. A session whose cache is still warm keeps its account and its model."))
    @Option(name: .long, help: ArgumentHelp(L("Account: a profile, or auto."))) var account: String?
    @Option(name: .long, help: ArgumentHelp(L("Model: opus, sonnet, haiku, fable, a full name, or auto."))) var model: String?
    @Option(name: .long, help: ArgumentHelp(L("Effort: low, medium, high, xhigh, max, or auto."))) var effort: String?
    @Flag(inversion: .prefixedNo, help: ArgumentHelp(L("Also for resumed sessions."))) var resumed: Bool?
    @Option(name: .long, help: ArgumentHelp(L("This session keeps its own account, model and effort."))) var keep: String?
    @Option(name: .long, help: ArgumentHelp(L("This session follows the general choice again."))) var follow: String?
    @OptionGroup var opts: JSONOption

    func validate() throws {
        if let effort, effort != "auto", EffortLevel.rank(effort) < 0 {
            throw ValidationError(L(format: "effort expected: %@", EffortLevel.order.joined(separator: ", ")))
        }
    }

    func run() throws {
        if let keep { _ = daemonCall("setup.own", ["id": .string(keep), "on": true]) }
        if let follow { _ = daemonCall("setup.own", ["id": .string(follow), "on": false]) }
        var p: [String: JSONValue] = [:]
        if let account { p["account"] = account == "auto" ? .null : .int(resolveProfile(account).id) }
        if let model { p["model"] = model == "auto" ? .null : .string(model) }
        if let effort { p["effort"] = effort == "auto" ? .null : .string(effort) }
        if let resumed { p["resumes"] = .bool(resumed) }
        let r = p.isEmpty ? daemonCall("setup.get") : daemonCall("setup.set", .object(p))
        if opts.json { printJSON(r); return }
        let auto = L("automatic")
        print([r["account_label"]?.stringValue ?? auto, r["model"]?.stringValue ?? auto, r["effort"]?.stringValue ?? auto].joined(separator: " · "))
        print(r["resumes"]?.boolValue == true ? L("for new sessions and resumed ones") : L("for new sessions only"))
        for id in r["own_sessions"]?.stringArray ?? [] { print(L(format: "keeps its own: %@", String(id.prefix(8)))) }
    }
}
