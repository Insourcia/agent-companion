import AgtCore
import ArgumentParser
import Foundation

/// `agco integrations webhook show|set|test|secret` and `agco integrations ntfy show|set|test`: outbound webhook and
/// phone notifications (docs/integrations.md).
struct IntegrationsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "integrations", abstract: "Outbound integrations (webhook, ntfy).",
        subcommands: [WebhookCommand.self, NtfyCommand.self])
}

struct WebhookCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "webhook", abstract: "POST app events to a URL (Home Assistant, n8n, Node-RED, Zapier…).",
        subcommands: [WebhookShowCommand.self, WebhookSetCommand.self, WebhookTestCommand.self, WebhookSecretCommand.self],
        defaultSubcommand: WebhookShowCommand.self)
}

struct WebhookShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Settings and last delivery.")
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("integrations.webhook.get")
        if opts.json { printJSON(r); return }
        print("webhook: \(r["enabled"]?.boolValue == true ? "on" : "off")")
        print("url: \(r["url"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "(none)")")
        let types = r["types"]?.stringArray ?? []
        print("events: \(types.isEmpty ? "all" : types.joined(separator: ", "))")
        print("privacy: \(r["privacy"]?.stringValue ?? "metadata")")
        print("signing secret: \(r["has_secret"]?.boolValue == true ? "stored (agco integrations webhook secret)" : "none yet")")
        print("quota thresholds: \((r["quota_thresholds"]?.arrayValue ?? []).compactMap(\.intValue).map(String.init).joined(separator: ", ")) %")
        print(Self.statusLine(r["status"] ?? .null))
    }

    static func statusLine(_ s: JSONValue) -> String {
        var parts = ["delivered \(s["delivered"]?.intValue ?? 0)", "failed \(s["failed"]?.intValue ?? 0)"]
        if let d = s["dropped"]?.intValue, d > 0 { parts.append("dropped \(d)") }
        if let q = s["queued"]?.intValue, q > 0 { parts.append("queued \(q)") }
        var line = "deliveries: " + parts.joined(separator: " · ")
        if let at = s["last_attempt_at"]?.stringValue {
            line += "\nlast attempt: \(at) \(s["last_event_type"]?.stringValue ?? "")"
            if let e = s["last_error"]?.stringValue { line += " · error: \(e)" }
            else if let st = s["last_http_status"]?.intValue { line += " · HTTP \(st)" }
        }
        return line
    }
}

struct WebhookSetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set", abstract: "Change the webhook settings.",
        discussion: """
        agco integrations webhook set --url https://example.com/hook --on
        agco integrations webhook set --types 'session.*,quota.threshold_crossed' --privacy titles
        Plain http is accepted only for this Mac and the local network (http://homeassistant.local:8123/…).
        Turning the webhook on creates its signing secret in the keychain.
        """)
    @Option(name: .long, help: "Receiver URL.") var url: String?
    @Option(name: .long, help: "Event types or patterns, comma separated (session.*, quota.reset). '*' for all.") var types: String?
    @Option(name: .long, help: "metadata (default) or titles.") var privacy: String?
    @Option(name: .long, help: "Quota thresholds in percent, comma separated (default 50,75,90,100).") var quotaThresholds: String?
    @Flag(name: .customLong("on"), help: "Turn the webhook on.") var on = false
    @Flag(name: .customLong("off"), help: "Turn the webhook off.") var off = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        if on && off { fail("--on and --off are exclusive", code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = [:]
        if let url { p["url"] = .string(url) }
        if let types { p["types"] = .array(Self.list(types).map(JSONValue.string)) }
        if let privacy { p["privacy"] = .string(privacy) }
        if let quotaThresholds {
            let values = Self.list(quotaThresholds).compactMap(Double.init)
            p["quota_thresholds"] = .array(values.map { .double($0) })
        }
        if on { p["enabled"] = true }
        if off { p["enabled"] = false }
        guard !p.isEmpty else { fail("nothing to change (see --help)", code: ExitCode.validationFailure.rawValue) }
        let r = daemonCall("integrations.webhook.set", .object(p))
        if opts.json { printJSON(r); return }
        print("webhook \(r["enabled"]?.boolValue == true ? "on" : "off") · \(r["url"]?.stringValue ?? "")")
    }

    static func list(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

struct WebhookTestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "test", abstract: "Send an integration.test event now.")
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("integrations.webhook.test")
        if opts.json { printJSON(r); return }
        let ok = r["ok"]?.boolValue == true
        print("\(ok ? "delivered" : "not delivered"): \(r["detail"]?.stringValue ?? "") · event \(r["event_id"]?.stringValue ?? "")")
        if !ok { Foundation.exit(Exit.error) }
    }
}

struct WebhookSecretCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "secret", abstract: "Print the signing secret (or make a new one).")
    @Flag(name: .long, help: "Replace the secret: the receiver must be updated.") var rotate = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("integrations.webhook.secret", rotate ? JSONValue.object(["rotate": true]) : nil)
        if opts.json { printJSON(r); return }
        print(r["secret"]?.stringValue ?? "")
    }
}

struct NtfyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ntfy", abstract: "Mirror the Mac's notifications to an ntfy topic, for the phone.",
        subcommands: [NtfyShowCommand.self, NtfySetCommand.self, NtfyTestCommand.self],
        defaultSubcommand: NtfyShowCommand.self)
}

struct NtfyShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Settings and last delivery.")
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("integrations.ntfy.get")
        if opts.json { printJSON(r); return }
        print("ntfy: \(r["enabled"]?.boolValue == true ? "on" : "off")")
        print("topic URL: \(r["url"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "(none)")")
        print("categories: \((r["categories"]?.stringArray ?? []).joined(separator: ", "))")
        print("detail: \(r["detail"]?.stringValue ?? "full")")
        print("access token: \(r["has_token"]?.boolValue == true ? "stored in the keychain" : "none")")
        print(WebhookShowCommand.statusLine(r["status"] ?? .null))
    }
}

struct NtfySetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set", abstract: "Change the ntfy settings.",
        discussion: """
        agco integrations ntfy set --url https://ntfy.sh/agco-k3v9x2m7q4w8p5r6t2z --on
        agco integrations ntfy set --categories quota,attention,resume --detail category
        Categories: quota, attention, resume, messages, team. Detail: full (title and text as on the Mac) or
        category (one generic line). On ntfy.sh, anyone who knows the topic name can read it: pick a long random one.
        --token stores an access token in the keychain for a protected server; --token '' removes it.
        """)
    @Option(name: .long, help: "Topic URL (https://ntfy.sh/<topic>).") var url: String?
    @Option(name: .long, help: "Categories, comma separated.") var categories: String?
    @Option(name: .long, help: "full (default) or category.") var detail: String?
    @Option(name: .long, help: "Access token for a protected server; empty to remove it.") var token: String?
    @Flag(name: .customLong("on"), help: "Turn ntfy on.") var on = false
    @Flag(name: .customLong("off"), help: "Turn ntfy off.") var off = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        if on && off { fail("--on and --off are exclusive", code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = [:]
        if let url { p["url"] = .string(url) }
        if let categories { p["categories"] = .array(WebhookSetCommand.list(categories).map(JSONValue.string)) }
        if let detail { p["detail"] = .string(detail) }
        if let token { p["token"] = .string(token) }
        if on { p["enabled"] = true }
        if off { p["enabled"] = false }
        guard !p.isEmpty else { fail("nothing to change (see --help)", code: ExitCode.validationFailure.rawValue) }
        let r = daemonCall("integrations.ntfy.set", .object(p))
        if opts.json { printJSON(r); return }
        print("ntfy \(r["enabled"]?.boolValue == true ? "on" : "off") · \(r["url"]?.stringValue ?? "")")
    }
}

struct NtfyTestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "test", abstract: "Send a test notification now.")
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("integrations.ntfy.test")
        if opts.json { printJSON(r); return }
        let ok = r["ok"]?.boolValue == true
        print("\(ok ? "delivered" : "not delivered"): \(r["detail"]?.stringValue ?? "")")
        if !ok { Foundation.exit(Exit.error) }
    }
}

/// `agco events [--follow] [--type …]`: public events as JSON lines, one envelope per line.
struct EventsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "events", abstract: "App events as JSON lines (recent ones, or live with --follow).",
        discussion: """
        agco events --follow --type 'session.*' | jq -c 'select(.type=="session.waiting_input")'
        Without --follow: the last events kept by the daemon (at most 100, since it started).
        Envelope format and event catalog: docs/integrations.md.
        """)
    @Flag(name: .shortAndLong, help: "Keep the connection open and print events as they happen.") var follow = false
    @Option(name: .customLong("type"), help: "Event type or pattern (session.*). Repeatable; default: all.") var types: [String] = []
    @Option(name: .long, help: "metadata (default) or titles.") var privacy = "metadata"

    func run() throws {
        let patterns = types.flatMap(WebhookSetCommand.list)
        guard follow else {
            let r = daemonCall("events.recent", ["types": .array(patterns.map(JSONValue.string)), "privacy": .string(privacy)])
            for e in r.arrayValue ?? [] { Self.emit(e) }
            return
        }
        let path = AgtPaths().socket.path
        guard let fd = UnixSocket.connect(path: path) else { fail("the daemon does not answer (\(path))", code: Exit.unreachable) }
        let req = AgtRequest(id: 1, method: "events.subscribe",
                             params: ["types": .array((patterns.isEmpty ? ["*"] : patterns).map(JSONValue.string)), "privacy": .string(privacy)])
        guard var data = try? JSONEncoder.agtLine.encode(req) else { fail("encoding", code: Exit.error) }
        data.append(0x0A)
        guard UnixSocket.writeAll(fd, data) else { fail("the daemon closed the connection", code: Exit.unreachable) }
        var lb = LineBuffer(limit: 1 << 20)
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { fail("the daemon closed the connection", code: Exit.unreachable) }
            for line in lb.append(Data(buf[0..<n])) {
                guard let v = try? JSONDecoder().decode(JSONValue.self, from: line) else { continue }
                if v["ok"]?.boolValue == false {
                    fail(v["error"]?["message"]?.stringValue ?? "subscription refused", code: Exit.error)
                }
                if v["type"] != nil, v["schema"] != nil { Self.emit(v) }
            }
        }
    }

    /// One compact line per envelope, flushed at once so a pipe gets it right away.
    static func emit(_ v: JSONValue) {
        guard var d = try? JSONEncoder.agtLine.encode(v) else { return }
        d.append(0x0A)
        FileHandle.standardOutput.write(d)
    }
}
