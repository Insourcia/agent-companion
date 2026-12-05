import AgtCore
import ArgumentParser
import Foundation

/// `agco stall-alert [on|off] [--minutes N]`: the notification for a session that may be stuck, and the sessions that
/// look stuck right now.
struct StallAlertCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stall-alert",
        abstract: L("Notification when a working session produces nothing: setting, and sessions that look stuck."))
    @Argument(help: ArgumentHelp(L("on or off; without a value, shows the setting."))) var state: String?
    @Option(name: .long, help: ArgumentHelp(L("Minutes with no output before notifying (5 to 60, default 15)."))) var minutes: Int?
    @OptionGroup var opts: JSONOption

    func validate() throws {
        if let state, !["on", "off"].contains(state) { throw ValidationError(L("expected value: on or off")) }
        if let minutes, !StallDetector.minutesRange.contains(minutes) {
            throw ValidationError(L(format: "--minutes: from %lld to %lld", Int64(StallDetector.minutesRange.lowerBound), Int64(StallDetector.minutesRange.upperBound)))
        }
    }

    func run() throws {
        if let state { _ = daemonCall("settings.set", ["key": .string(StallDetector.enabledKey), "value": .bool(state == "on")]) }
        if let minutes { _ = daemonCall("settings.set", ["key": .string(StallDetector.minutesKey), "value": .int(Int64(minutes))]) }
        let r = daemonCall("stall.status")
        if opts.json { printJSON(r); return }
        let n = r["minutes"]?.intValue ?? Int64(StallDetector.defaultMinutes)
        print(r["enabled"]?.boolValue == false ? L("stall alert: off") : L(format: "stall alert: on · after %lld min with no output", n))
        let stalled = r["stalled"]?.arrayValue ?? []
        if stalled.isEmpty { print(L("No session looks stuck.")); return }
        for s in stalled {
            let since = StallDetector.label(since: s["last_output_at"]?.intValue ?? nowMs())
            print("⚠️ \(s["session_id"]?.stringValue?.prefix(8) ?? "")  \(pad(s["title"]?.stringValue ?? "", 50)) \(since)")
        }
    }
}
