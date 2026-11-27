import AgtCore
import AgtQuota
import ArgumentParser
import Foundation
import GRDB

struct QuotasCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "quotas",
        abstract: "Quotas Claude Code par profil (fenêtre 5 h, semaine, par modèle) et conseil de bascule.",
        subcommands: [QuotasShowCommand.self, QuotasCompareCommand.self, QuotasStatuslineCommand.self, QuotasDirectCommand.self], defaultSubcommand: QuotasShowCommand.self)
}

struct QuotasShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Derniers relevés.")
    @Flag(name: .long, help: "Relever maintenant (endpoint d'usage).") var refresh = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall(refresh ? "quota.refresh" : "quota.status", .object([:]))
        if opts.json { printJSON(r); return }
        // Comme la vue Quotas (philosophie d'Agent Burn) : ce qui reste, l'écart au rythme régulier, le verdict.
        let now = Date()
        for p in r.arrayValue ?? [] {
            let at = p["read_at"]?.intValue.map { "relevé \(formatAgo($0)) (\(p["source"]?.stringValue == "statusline" ? "statusline" : "endpoint"))" } ?? "aucun relevé"
            let plan = p["plan"]?.stringValue.map { " · \($0)" } ?? ""
            print("\(p["label"]?.stringValue ?? "?")\(plan)  \(at)")
            var forecasts: [String: QuotaForecast] = [:]
            for w in p["windows"]?.arrayValue ?? [] {
                let name = w["window"]?.stringValue ?? ""
                let label = name == "five_hour" ? "5 h" : name == "seven_day" ? "semaine" : "semaine " + name.replacingOccurrences(of: "seven_day:", with: "")
                let used = w["utilization"]?.doubleValue ?? 0
                let fc = QuotaForecast(window: name, utilization: used, resetsAt: w["resets_at"]?.intValue, readAt: p["read_at"]?.intValue ?? nowMs(),
                                       cycleStart: w["cycle_start"]?.intValue, rhythm: w["rhythm"]?.arrayValue?.compactMap(\.doubleValue))
                forecasts[name] = fc
                let rest = QuotaText.percent(max(0, 100 - used)).padding(toLength: 7, withPad: " ", startingAt: 0)
                let detail = fc.map { f in
                    let r = f.reset > now ? "réinitialisation dans \(QuotaText.duration(f.reset.timeIntervalSince(now)))" : "réinitialisée"
                    return " restants · \(QuotaText.pace(f.paceDelta)) · \(r)"
                } ?? " restants"
                print("  \(label.padding(toLength: 16, withPad: " ", startingAt: 0)) \(rest)\(detail)")
            }
            let session = forecasts["five_hour"].flatMap { $0.reset > now ? $0 : nil }
            if let v = QuotaVerdicts.verdict(session: session, weekly: forecasts["seven_day"], now: now) {
                print("  \(v.atRisk ? "⚠" : "✓") \(v.headline) \(v.detail)")
            }
            if let e = p["error"]?.stringValue { print("  ! \(e)") }
            if let a = p["advice"]?.stringValue { print("  → \(a)") }
            if p["statusline_installed"]?.boolValue == true { print("  statusline de repli installée") }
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
    fail("profil \(label) inconnu", code: Exit.notFound)
}

struct QuotasStatuslineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "statusline",
        abstract: "Installe ou retire la statusline de repli d'un profil (elle s'enchaîne à la statusline existante).",
        discussion: "Modifie settings.json du profil (sauvegardé une fois en settings.json.agt-bak).")
    @Option(name: .long, help: "Profil (claude-2, ou chemin).") var profile: String
    @Flag(name: .long, help: "Installer.") var install = false
    @Flag(name: .long, help: "Retirer.") var uninstall = false
    func run() throws {
        guard install != uninstall else { fail("--install ou --uninstall", code: ExitCode.validationFailure.rawValue) }
        let r = daemonCall("quota.statusline.install", ["profile": .int(profileID(profile)), "enabled": .bool(install)])
        if install {
            print("statusline de repli installée pour \(profile)" + (r["chained"]?.stringValue.map { ", enchaînée à : \($0)" } ?? ""))
        } else {
            print("statusline de repli retirée pour \(profile)")
        }
    }
}

/// Relevé direct (jeton de Claude Code + endpoint d'usage) : allumé par défaut, coupé dans Réglages ou ici.
struct QuotasDirectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "direct",
        abstract: "Relevé direct des quotas : état, on ou off.",
        discussion: """
        Le relevé direct lit le jeton OAuth de Claude Code dans le trousseau et appelle un endpoint d'usage non documenté \
        d'Anthropic. Allumé par défaut. La page légale de Claude Code interdit aux outils tiers de collecter les jetons de \
        session : le risque porte sur le compte Claude. Coupé, les quotas viennent de la statusline (agco quotas statusline).
        """)
    @Argument(help: "on ou off ; sans argument, affiche l'état.") var state: String?
    func run() throws {
        var params: [String: JSONValue] = [:]
        if let st = state {
            guard st == "on" || st == "off" else { fail("on ou off attendu", code: ExitCode.validationFailure.rawValue) }
            params["enabled"] = .bool(st == "on")
        }
        let r = daemonCall("quota.direct", .object(params))
        print(r["enabled"]?.boolValue == true ? "relevé direct : activé (jeton de Claude Code, endpoint d'usage)"
                                               : "relevé direct : coupé (quotas par la statusline)")
    }
}

/// Appelé par le script de statusline : transmet l'entrée de Claude Code au démon, sans jamais échouer bruyamment.
struct StatuslineReportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "statusline-report", abstract: "Usage interne (statusline de repli).",
                                                    shouldDisplay: false)
    @Option(name: .long) var configDir: String
    func run() throws {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard !data.isEmpty else { return }
        _ = try? AgtClient().call("quota.statusline", ["config_dir": .string(configDir), "payload": .string(String(decoding: data, as: UTF8.self))])
    }
}

/// Critère de retrait d'Agent Burn (§9, écart 44) : pendant 7 jours, mêmes valeurs qu'Agent Burn à 1 point près,
/// pour les deux profils. Par défaut, croise l'historique d'Agent Burn (`quota-readings.csv`, lu sans y écrire)
/// avec le nôtre, jour par jour ; `--live` compare seulement les deux derniers relevés.
struct QuotasCompareCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "compare", abstract: "Compare les relevés avec ceux d'Agent Burn (critère de retrait, §9).",
                                                    shouldDisplay: false)
    @Option(name: .long, help: "Écart toléré, en points.") var tolerance = 1.0
    @Option(name: .long, help: "Jours examinés.") var days = 7
    @Option(name: .long, help: "Écart d'heure maximal entre deux relevés comparés, en minutes (10 avec --live).") var window: Int?
    @Option(name: .long, help: "Historique d'Agent Burn (quota-readings.csv).") var file: String?
    @Flag(name: .long, help: "Comparer seulement le dernier relevé de chacun (cache d'Agent Burn).") var live = false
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
            fail("historique d'Agent Burn illisible (\(url.path))", code: Exit.error)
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
        print("Critère de retrait d'Agent Burn : 7 jours de suite aux mêmes valeurs, à \(QuotaText.number(tolerance)) point près, pour chaque profil.")
        let pct: (Double?) -> String = { $0.map(QuotaText.percent) ?? "absent" }
        for p in out {
            let label = p["profile"]?.stringValue ?? "?"
            guard p["tracked"]?.boolValue == true else {
                print("\n\(label) : hors de la liste d'Agent Burn, non concerné par le critère")
                continue
            }
            let streak = p["streak"]?.intValue ?? 0
            let last = p["agent_burn_last"]?.intValue.map { "dernier relevé d'Agent Burn \(formatAgo($0))" } ?? "aucun relevé d'Agent Burn sur la période"
            print("\n\(label) : \(streak)/7 jours conformes d'affilée · \(last)")
            let byDay = Dictionary(uniqueKeysWithValues: (p["days"]?.arrayValue ?? []).compactMap { d in d["day"]?.stringValue.map { ($0, d) } })
            for day in dayList {
                guard let d = byDay[day] else { print("  \(day)  ·  pas de relevé commun"); continue }
                let n = d["pairs"]?.intValue ?? 0
                if d["ok"]?.boolValue == true {
                    print("  \(day)  ✓  \(n) comparaisons, écart max \(QuotaText.number(d["max_diff"]?.doubleValue ?? 0)) pt")
                } else {
                    let w = d["worst"]
                    let worst = w.map { w in
                        let name = w["window"]?.stringValue == "five_hour" ? "5 h" : "semaine"
                        return " (pire : \(name) à \(formatAgo(w["at"]?.intValue ?? 0)), app \(pct(w["app"]?.doubleValue)), Agent Burn \(pct(w["agent_burn"]?.doubleValue)))"
                    } ?? ""
                    print("  \(day)  ✗  \(d["mismatches"]?.intValue ?? 0) écarts sur \(n)\(worst)")
                }
            }
        }
        print(reached ? "\nCritère atteint : Agent Burn peut être retiré." : "\nCritère non atteint.")
        if anyMismatch { throw ExitCode(1) }
    }

    func runLive() throws {
        let window = self.window ?? 10
        let status = daemonCall("quota.status", .object([:]))
        let cache = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/agent-burn")
        var verdicts: [JSONValue] = []
        var allOK = true
        for p in status.arrayValue ?? [] {
            let label = p["label"]?.stringValue ?? "?"
            let dir = p["config_dir"]?.stringValue ?? ""
            let file = cache.appendingPathComponent("claude-usage-\(ClaudeKeychain.suffix(dir)).json")
            guard let d = try? Data(contentsOf: file), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                verdicts.append(["profile": .string(label), "verdict": "pas de relevé Agent Burn"]); continue
            }
            var body = o["body"]
            if let s = body as? String { body = try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
            let burnAt = (o["fetchedAt"] as? NSNumber)?.int64Value ?? 0
            let ours = p["windows"]?.arrayValue ?? []
            let ourAt = p["read_at"]?.intValue ?? 0
            guard let b = body as? [String: Any], let bodyData = try? JSONSerialization.data(withJSONObject: b),
                  let theirs = QuotaParse.endpoint(bodyData) else {
                verdicts.append(["profile": .string(label), "verdict": "cache Agent Burn illisible"]); continue
            }
            let gapMin = abs(ourAt - burnAt) / 60_000
            if gapMin > Int64(window) {
                verdicts.append(["profile": .string(label), "verdict": .string("relevés trop éloignés (\(gapMin) min) : non comparables")]); continue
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
            verdicts.append(["profile": .string(label), "verdict": .string(ok ? "conforme" : "écart"), "gap_min": .int(gapMin), "windows": .array(diffs)])
        }
        if opts.json { printJSON(.array(verdicts)); return }
        for v in verdicts {
            print("\(v["profile"]?.stringValue ?? "?") : \(v["verdict"]?.stringValue ?? "")" + (v["gap_min"]?.intValue.map { " (relevés à \($0) min d'écart)" } ?? ""))
            for w in v["windows"]?.arrayValue ?? [] {
                let f: (JSONValue?) -> String = { $0?.doubleValue.map { String(format: "%.0f %%", $0) } ?? "—" }
                print("  \(w["ok"]?.boolValue == true ? "✓" : "✗") \(w["window"]?.stringValue ?? "")  app \(f(w["app"]))  Agent Burn \(f(w["agent_burn"]))")
            }
        }
        if !allOK { throw ExitCode(1) }
    }
}
