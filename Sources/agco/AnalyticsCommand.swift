import AgtCore
import ArgumentParser
import Foundation

/// `agco analytics`: what the anonymous daily ping sends from this Mac, and turning it on or off (`UsagePing`).
struct AnalyticsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "analytics",
        abstract: L("Show the anonymous daily usage ping (what it sends), or turn it on or off."))
    @Argument(help: ArgumentHelp(L("on or off; without a value, shows what is sent."))) var value: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        if let value {
            guard value == "on" || value == "off" else { fail(L("expected value: on or off"), code: ExitCode.validationFailure.rawValue) }
            _ = daemonCall("settings.set", ["key": .string(UsagePing.enabledKey), "value": .bool(value == "on")])
        }
        let r = daemonCall("analytics.status", [:])
        if opts.json { printJSON(r); return }
        print(r["enabled"]?.boolValue == true ? L("Anonymous usage ping: on") : L("Anonymous usage ping: off"))
        if r["published_build"]?.boolValue != true { print(L("This copy is not a published build: it never sends anything.")) }
        print(L(format: "Identifier of this Mac: %@", r["install_id"]?.stringValue ?? "?"))
        print(L(format: "Last sent: %@", r["last_day"]?.stringValue ?? L("never")))
        print(L("Sent once a day:"))
        if case .object(let o)? = r["properties"] {
            for k in o.keys.sorted() { print("  \(k): \(o[k].map(Self.text) ?? "")") }
        }
    }

    static func text(_ v: JSONValue) -> String {
        switch v {
        case .string(let s): s
        case .bool(let b): b ? "true" : "false"
        case .int(let i): "\(i)"
        case .double(let d): "\(d)"
        default: "\(v)"
        }
    }
}
