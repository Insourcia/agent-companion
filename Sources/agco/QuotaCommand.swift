import AgtCore
import AgtQuota
import ArgumentParser
import Foundation
import GRDB

struct QuotasCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "quotas",
        abstract: L("Claude Code quotas per profile (5 h window, week, per model) and switch advice."),
        subcommands: [QuotasShowCommand.self, QuotasTeamCommand.self, QuotasCompareCommand.self, QuotasStatuslineCommand.self, QuotasDirectCommand.self, QuotasOpenWindowCommand.self], defaultSubcommand: QuotasShowCommand.self)
}

struct QuotasShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: L("Latest readings."))
    @Flag(name: .long, help: ArgumentHelp(L("Read now (usage endpoint)."))) var refresh = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall(refresh ? "quota.refresh" : "quota.status", .object([:]))
        if opts.json { printJSON(r); return }
        // Like the Quotas view (Agent Burn's philosophy): what remains, the gap to the steady pace, the verdict.
        let now = Date()
        for p in r.arrayValue ?? [] {
            let at = p["read_at"]?.intValue.map { L(format: "read %@ (%@)", formatAgo($0), p["source"]?.stringValue == "statusline" ? "statusline" : "endpoint") } ?? L("never read")
            let plan = p["plan"]?.stringValue.map { " · \($0)" } ?? ""
            print("\(p["label"]?.stringValue ?? "?")\(plan)  \(at)")
            var forecasts: [String: QuotaForecast] = [:]
            for w in p["windows"]?.arrayValue ?? [] {
                let name = w["window"]?.stringValue ?? ""
                let label = quotaWindowLabel(name)
                let used = w["utilization"]?.doubleValue ?? 0
                let fc = QuotaForecast(window: name, utilization: used, resetsAt: w["resets_at"]?.intValue, readAt: p["read_at"]?.intValue ?? nowMs(),
                                       cycleStart: w["cycle_start"]?.intValue, rhythm: w["rhythm"]?.arrayValue?.compactMap(\.doubleValue), margin: w["margin"]?.doubleValue)
                forecasts[name] = fc
                let rest = QuotaText.percent(max(0, 100 - used)).padding(toLength: 7, withPad: " ", startingAt: 0)
                let detail = fc.map { f in
                    let r = f.reset > now ? L(format: "resets in %@", QuotaText.duration(f.reset.timeIntervalSince(now))) : L("already reset")
                    // No pace from an old reading: the line above gives its date, the verdict below says so.
                    return " " + (f.isOld(at: now) ? L("left") + " · " + r : L(format: "left · %@ · %@", QuotaText.pace(f.paceDelta), r))
                } ?? " " + L("left")
                print("  \(label.padding(toLength: 16, withPad: " ", startingAt: 0)) \(rest)\(detail)")
            }
            let session = forecasts["five_hour"].flatMap { $0.reset > now ? $0 : nil }
            if let v = QuotaVerdicts.verdict(session: session, weekly: forecasts["seven_day"], now: now) {
                let mark = switch v.level { case .risk: "⚠"; case .tight: "~"; case .ok: "✓"; case .old: "?" }
                print("  \(mark) \(v.headline) \(v.detail)")
            }
            if let e = p["error"]?.stringValue { print("  ! \(e)") }
            if let a = p["advice"]?.stringValue { print("  → \(a)") }
            if p["statusline_installed"]?.boolValue == true { print("  " + L("fallback statusline installed")) }
        }
        // Colleagues who share theirs, if any. A daemon older than shared quotas does not know the method: nothing.
        if let t = try? AgtClient().call("peer.quotas", .object([:])) {
            let shared = (t["teams"]?.arrayValue ?? []).filter { !($0["people"]?.arrayValue ?? []).isEmpty }
            if !shared.isEmpty { print(""); printTeamQuotas(shared) }
        }
    }
}

/// `agco quotas team`: what colleagues of the peer-to-peer teams share (Settings › Team › Features › Share my quotas).
struct QuotasTeamCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "team", abstract: L("Quotas shared by colleagues of the peer-to-peer teams."),
        discussion: L("A colleague's quotas show once they turn on Settings › Team › Features › Share my quotas, in the app."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("peer.quotas", .object([:]))
        if opts.json { printJSON(r); return }
        let teams = r["teams"]?.arrayValue ?? []
        if teams.isEmpty { print(L("No peer-to-peer team on this Mac.")); return }
        printTeamQuotas(teams)
    }
}

func quotaWindowLabel(_ name: String) -> String {
    name == "five_hour" ? "5 h" : name == "seven_day" ? L("week") : L(format: "week %@", name.replacingOccurrences(of: "seven_day:", with: ""))
}

/// One block per team: whether this Mac shares, then each colleague who shares, their accounts and what is left.
func printTeamQuotas(_ teams: [JSONValue]) {
    let now = Date()
    for t in teams {
        let mine = t["sharing"]?.boolValue == true ? L("you share yours") : L("you do not share yours")
        print(L(format: "Team %@", t["name"]?.stringValue ?? "?") + " · " + mine)
        let people = t["people"]?.arrayValue ?? []
        if people.isEmpty { print("  " + L("no colleague shares their quotas")) }
        for p in people {
            print("  \(p["name"]?.stringValue ?? "?")  " + (p["updated_at"]?.intValue.map { L(format: "updated %@", formatAgo($0)) } ?? ""))
            for a in p["accounts"]?.arrayValue ?? [] {
                print("    \(a["label"]?.stringValue ?? "?")" + (a["plan"]?.stringValue.map { " · \($0)" } ?? ""))
                for w in a["windows"]?.arrayValue ?? [] {
                    let left = QuotaText.percent(Double(max(0, 100 - (w["used"]?.intValue ?? 0)))).padding(toLength: 7, withPad: " ", startingAt: 0)
                    let reset = w["resets_at"]?.intValue.map { Date(timeIntervalSince1970: Double($0) / 1000) }.flatMap { r in
                        r > now ? " · " + L(format: "resets in %@", QuotaText.duration(r.timeIntervalSince(now))) : nil
                    } ?? ""
                    print("      \(quotaWindowLabel(w["window"]?.stringValue ?? "").padding(toLength: 16, withPad: " ", startingAt: 0)) \(left) \(L("left"))\(reset)")
                }
            }
        }
    }
}

func profileID(_ label: String) -> Int64 {
    let db = openReadOnly()
    let rows = (try? db.read { db in try Row.fetchAll(db, sql: "SELECT id, config_dir, label FROM profiles") }) ?? []
    for r in rows {
        let dir: String = r["config_dir"]
        let l: String? = r["label"]
        if l == label || (dir as NSString).lastPathComponent.replacingOccurrences(of: ".", with: "") == label || dir == label { return r["id"] }
    }
    fail(L(format: "unknown profile %@", label), code: Exit.notFound)
}

struct QuotasStatuslineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "statusline",
        abstract: L("Installs or removes a profile's fallback statusline (it chains to the existing statusline)."),
        discussion: L("Changes the profile's settings.json (backed up once as settings.json.agt-bak)."))
    @Option(name: .long, help: ArgumentHelp(L("Profile (claude-2, or path)."))) var profile: String
    @Flag(name: .long, help: ArgumentHelp(L("Install."))) var install = false
    @Flag(name: .long, help: ArgumentHelp(L("Uninstall."))) var uninstall = false
    func run() throws {
        guard install != uninstall else { fail(L("--install or --uninstall"), code: ExitCode.validationFailure.rawValue) }
        let r = daemonCall("quota.statusline.install", ["profile": .int(profileID(profile)), "enabled": .bool(install)])
        if install {
            print(L(format: "fallback statusline installed for %@", profile) + (r["chained"]?.stringValue.map { L(format: ", chained to: %@", $0) } ?? ""))
        } else {
            print(L(format: "fallback statusline removed for %@", profile))
        }
    }
}

/// Direct reading (Claude Code token + usage endpoint): on by default, turned off in Settings or here.
struct QuotasDirectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "direct",
        abstract: L("Direct quota reading: status, on or off."),
        discussion: L("""
        Direct reading reads Claude Code's OAuth token from the keychain and calls an undocumented Anthropic usage \
        endpoint. On by default. Claude Code's legal page forbids third-party tools from collecting session tokens: \
        the risk is on the Claude account. When off, quotas come from the statusline (agco quotas statusline).
        """))
    @Argument(help: ArgumentHelp(L("on or off; with no argument, shows the status."))) var state: String?
    func run() throws {
        var params: [String: JSONValue] = [:]
        if let st = state {
            guard st == "on" || st == "off" else { fail(L("on or off expected"), code: ExitCode.validationFailure.rawValue) }
            params["enabled"] = .bool(st == "on")
        }
        let r = daemonCall("quota.direct", .object(params))
        print(r["enabled"]?.boolValue == true ? L("direct reading: on (Claude Code token, usage endpoint)")
                                               : L("direct reading: off (quotas from the statusline)"))
    }
}

/// Opens the 5-hour window as soon as it is free (`WindowOpener`): state and counter, on or off for a profile's account.
struct QuotasOpenWindowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open-window",
        abstract: L("Open the 5-hour window as soon as it is free: status, on or off."),
        discussion: L("""
        Sends one word to Haiku with claude -p after each reset, day and night, while the Mac is awake. It uses a little \
        of the account's quota, and leaves no session. Off by default.
        """))
    @Argument(help: ArgumentHelp(L("on or off; with no argument, shows the status."))) var state: String?
    @Option(name: .long, help: ArgumentHelp(L("Profile (label or folder)."))) var profile: String?
    func run() throws {
        let cards = (daemonCall("quota.status", .object([:])).arrayValue ?? []).filter { $0["open_window"] != nil }
        func name(_ c: JSONValue) -> String { c["label"]?.stringValue ?? "?" }
        let chosen = profile.map { p in cards.filter { name($0) == p || ($0["config_dir"]?.stringValue as NSString?)?.lastPathComponent == p || $0["config_dir"]?.stringValue == p } } ?? cards
        guard !chosen.isEmpty else { fail(L("No account with a 5-hour window here."), code: ExitCode.validationFailure.rawValue) }
        if let st = state {
            guard st == "on" || st == "off" else { fail(L("on or off expected"), code: ExitCode.validationFailure.rawValue) }
            guard chosen.count == 1 else { fail(L(format: "Several accounts: choose one with --profile (%@).", chosen.map(name).joined(separator: ", ")), code: ExitCode.validationFailure.rawValue) }
            let r = daemonCall("quota.open_window", ["profile": .int(chosen[0]["profile_id"]?.intValue ?? 0), "enabled": .bool(st == "on")])
            print("\(name(chosen[0])): \(r["enabled"]?.boolValue == true ? "on" : "off")")
            return
        }
        for c in chosen {
            let o = c["open_window"]
            print("\(name(c)): \(o?["enabled"]?.boolValue == true ? "on" : "off")"
                + (WindowOpener.Summary(opened: Int(o?["opened"]?.intValue ?? 0), used: Int(o?["used"]?.intValue ?? 0), gainedMs: o?["gained_ms"]?.intValue ?? 0).text.map { " · \($0)" } ?? ""))
            if let e = o?["error"]?.stringValue { print("  ! \(e)") }
        }
    }
}

/// Called by the statusline script: forwards Claude Code's input to the daemon, never failing loudly.
struct StatuslineReportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "statusline-report", abstract: L("Internal use (fallback statusline)."),
                                                    shouldDisplay: false)
    @Option(name: .long) var configDir: String
    func run() throws {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard !data.isEmpty else { return }
        _ = try? AgtClient().call("quota.statusline", ["config_dir": .string(configDir), "payload": .string(String(decoding: data, as: UTF8.self))])
    }
}

/// Agent Burn removal criterion (§9, gap 44): for 7 days, the same values as Agent Burn within 1 point,
/// for both profiles. By default, matches Agent Burn's history (`quota-readings.csv`, read without writing to it)
/// against ours, day by day; `--live` only compares the two latest readings.
struct QuotasCompareCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "compare", abstract: L("Compares the readings with Agent Burn's (removal criterion, §9)."),
                                                    shouldDisplay: false)
    @Option(name: .long, help: ArgumentHelp(L("Tolerated gap, in points."))) var tolerance = 1.0
    @Option(name: .long, help: ArgumentHelp(L("Days examined."))) var days = 7
    @Option(name: .long, help: ArgumentHelp(L("Maximum time gap between two compared readings, in minutes (10 with --live)."))) var window: Int?
    @Option(name: .long, help: ArgumentHelp(L("Agent Burn history (quota-readings.csv)."))) var file: String?
    @Flag(name: .long, help: ArgumentHelp(L("Compare only the latest reading of each (Agent Burn cache)."))) var live = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        if live { try runLive() } else { try runHistory() }
    }

    func runHistory() throws {
        let cal = Calendar.current
        let now = Date()
        let dayFormat = DateFormatter()
        dayFormat.locale = Locale(identifier: "en_US_POSIX"); dayFormat.dateFormat = "yyyy-MM-dd"
        let today = dayFormat.string(from: now)
        let since = cal.date(byAdding: .day, value: -(days - 1), to: cal.startOfDay(for: now)) ?? now
        let sinceMs = Int64(since.timeIntervalSince1970 * 1000)
        let url = file.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? AgentBurnHistory.defaultFile
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            fail(L(format: "Agent Burn history unreadable (%@)", url.path), code: Exit.error)
        }
        let theirs = AgentBurnHistory.parse(text, since: sinceMs - 600_000)
        let tracked = Set(AgentBurnHistory.trackedDirs(text))
        let db = openReadOnly()
        let (profiles, ours) = try db.read { db -> ([(String, String)], [AgentBurnHistory.Ours]) in
            let p = try Row.fetchAll(db, sql: "SELECT config_dir, label FROM profiles WHERE enabled=1 AND agent='claude-code' ORDER BY config_dir").map { r -> (String, String) in
                let dir: String = r["config_dir"]
                let label: String? = r["label"]
                return (dir, label ?? (dir as NSString).lastPathComponent.replacingOccurrences(of: ".", with: ""))
            }
            let o = try Row.fetchAll(db, sql: """
                SELECT p.config_dir, q."window", q.utilization, q.resets_at, q.read_at FROM quota_readings q
                JOIN profiles p ON p.id = q.profile_id WHERE q.read_at >= ?
                """, arguments: [sinceMs - 600_000]).map {
                AgentBurnHistory.Ours(configDir: $0[0], window: $0[1], used: $0[2], resetsAt: $0[3], readAt: $0[4])
            }
            return (p, o)
        }
        let result = AgentBurnHistory.compare(theirs: theirs, ours: ours, tolerance: tolerance,
                                              maxGapMs: Int64(window ?? 3) * 60_000, calendar: cal)
            .filter { $0.day >= dayFormat.string(from: since) }
        let dayList = (0..<days).reversed().compactMap { cal.date(byAdding: .day, value: -$0, to: now).map(dayFormat.string) }

        var out: [JSONValue] = []
        var anyMismatch = false
        var reached = !tracked.isEmpty
        for (dir, label) in profiles {
            let norm = AgentBurnHistory.normalize(dir)
            let mine = result.filter { $0.configDir == norm }
            let streak = AgentBurnHistory.streak(result, configDir: dir, today: today, calendar: cal)
            let lastBurn = theirs.filter { $0.configDir == norm }.map(\.at).max()
            let isTracked = tracked.contains(norm)
            anyMismatch = anyMismatch || mine.contains { $0.mismatches > 0 }
            if isTracked { reached = reached && streak >= 7 }
            out.append(.object([
                "profile": .string(label), "config_dir": .string(dir), "streak": .int(Int64(streak)), "tracked": .bool(isTracked),
                "agent_burn_last": lastBurn.map { .int($0) } ?? .null,
                "days": .array(mine.map { d in
                    var o: [String: JSONValue] = ["day": .string(d.day), "pairs": .int(Int64(d.pairs)), "mismatches": .int(Int64(d.mismatches)),
                                                  "missing": .int(Int64(d.missing)), "max_diff": .double(d.maxDiff), "ok": .bool(d.ok)]
                    if let w = d.worst {
                        o["worst"] = .object(["at": .int(w.at), "window": .string(w.window),
                                              "app": w.ours.map { .double($0) } ?? .null, "agent_burn": w.theirs.map { .double($0) } ?? .null])
                    }
                    return .object(o)
                }),
            ]))
        }
        if opts.json {
            printJSON(.object(["schema_version": .int(Int64(AgtSchema.version)), "tolerance": .double(tolerance), "days": .int(Int64(days)),
                               "reached": .bool(reached), "profiles": .array(out)]))
            if anyMismatch { throw ExitCode(1) }
            return
        }
        print(L(format: "Agent Burn removal criterion: 7 days in a row with the same values, within %@ point, for each profile.", QuotaText.number(tolerance)))
        let pct: (Double?) -> String = { $0.map(QuotaText.percent) ?? "absent" }
        for p in out {
            let label = p["profile"]?.stringValue ?? "?"
            guard p["tracked"]?.boolValue == true else {
                print("\n" + L(format: "%@: not in Agent Burn's list, not covered by the criterion", label))
                continue
            }
            let streak = p["streak"]?.intValue ?? 0
            let last = p["agent_burn_last"]?.intValue.map { L(format: "last Agent Burn reading %@", formatAgo($0)) } ?? L("no Agent Burn reading in the period")
            print("\n" + L(format: "%@: %lld/7 matching days in a row · %@", label, streak, last))
            let byDay = Dictionary(uniqueKeysWithValues: (p["days"]?.arrayValue ?? []).compactMap { d in d["day"]?.stringValue.map { ($0, d) } })
            for day in dayList {
                guard let d = byDay[day] else { print("  " + L(format: "%@  ·  no common reading", day)); continue }
                let n = d["pairs"]?.intValue ?? 0
                if d["ok"]?.boolValue == true {
                    print("  " + L(format: "%@  ✓  %lld comparisons, max gap %@ pt", day, n, QuotaText.number(d["max_diff"]?.doubleValue ?? 0)))
                } else {
                    let w = d["worst"]
                    let worst = w.map { w in
                        let name = w["window"]?.stringValue == "five_hour" ? "5 h" : L("week")
                        return L(format: " (worst: %@ at %@, app %@, Agent Burn %@)", name, formatAgo(w["at"]?.intValue ?? 0), pct(w["app"]?.doubleValue), pct(w["agent_burn"]?.doubleValue))
                    } ?? ""
                    print("  " + L(format: "%@  ✗  %lld gaps out of %lld%@", day, d["mismatches"]?.intValue ?? 0, n, worst))
                }
            }
        }
        print("\n" + (reached ? L("Criterion met: Agent Burn can be removed.") : L("Criterion not met.")))
        if anyMismatch { throw ExitCode(1) }
    }

    func runLive() throws {
        let window = self.window ?? 10
        let status = daemonCall("quota.status", .object([:]))
        let cache = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/agent-burn")
        // JSON verdicts stay in English whatever the Mac's language (a script reads them), `shown` is translated.
        var verdicts: [JSONValue] = []
        var shown: [String] = []
        var allOK = true
        for p in status.arrayValue ?? [] {
            let label = p["label"]?.stringValue ?? "?"
            let dir = p["config_dir"]?.stringValue ?? ""
            let file = cache.appendingPathComponent("claude-usage-\(ClaudeKeychain.suffix(dir)).json")
            guard let d = try? Data(contentsOf: file), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                verdicts.append(["profile": .string(label), "verdict": "no Agent Burn reading"]); shown.append(L("no Agent Burn reading")); continue
            }
            var body = o["body"]
            if let s = body as? String { body = try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
            let burnAt = (o["fetchedAt"] as? NSNumber)?.int64Value ?? 0
            let ours = p["windows"]?.arrayValue ?? []
            let ourAt = p["read_at"]?.intValue ?? 0
            guard let b = body as? [String: Any], let bodyData = try? JSONSerialization.data(withJSONObject: b),
                  let theirs = QuotaParse.endpoint(bodyData) else {
                verdicts.append(["profile": .string(label), "verdict": "Agent Burn cache unreadable"]); shown.append(L("Agent Burn cache unreadable")); continue
            }
            let gapMin = abs(ourAt - burnAt) / 60_000
            if gapMin > Int64(window) {
                verdicts.append(["profile": .string(label), "verdict": .string("readings too far apart (\(gapMin) min): not comparable")])
                shown.append(L(format: "readings too far apart (%lld min): not comparable", gapMin)); continue
            }
            var diffs: [JSONValue] = []
            var ok = true
            let names = Set(theirs.map(\.window)).union(ours.compactMap { $0["window"]?.stringValue })
            for n in names.sorted() {
                let a = ours.first { $0["window"]?.stringValue == n }?["utilization"]?.doubleValue
                let t = theirs.first { $0.window == n }?.utilization
                let same = (a == nil && t == nil) || (a != nil && t != nil && abs(a! - t!) <= tolerance)
                ok = ok && same
                diffs.append(["window": .string(n), "app": a.map { .double($0) } ?? .null, "agent_burn": t.map { .double($0) } ?? .null, "ok": .bool(same)])
            }
            allOK = allOK && ok
            verdicts.append(["profile": .string(label), "verdict": .string(ok ? "match" : "mismatch"), "gap_min": .int(gapMin), "windows": .array(diffs)])
            shown.append(ok ? L("match") : L("mismatch"))
        }
        if opts.json { printJSON(.array(verdicts)); return }
        for (v, text) in zip(verdicts, shown) {
            print(L(format: "%@: %@", v["profile"]?.stringValue ?? "?", text) + (v["gap_min"]?.intValue.map { L(format: " (readings %lld min apart)", $0) } ?? ""))
            for w in v["windows"]?.arrayValue ?? [] {
                let f: (JSONValue?) -> String = { $0?.doubleValue.map { String(format: "%.0f %%", $0) } ?? "—" }
                print("  \(w["ok"]?.boolValue == true ? "✓" : "✗") \(w["window"]?.stringValue ?? "")  app \(f(w["app"]))  Agent Burn \(f(w["agent_burn"]))")
            }
        }
        if !allOK { throw ExitCode(1) }
    }
}
