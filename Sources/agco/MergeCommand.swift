import AgtCore
import ArgumentParser
import Foundation

struct MergeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "merge",
        abstract: "Fusionne des sessions sur un même sujet en une nouvelle session, dans le profil et le projet du pivot.",
        discussion: """
        Sans --run, affiche le plan (ordre, contexte cumulé, obstacles). --run écrit la session fusionnée puis la compacte.
        --trash --yes met ensuite à la corbeille les sessions autres que le pivot. Le test de format (--selftest) doit
        avoir réussi sur la version installée de Claude Code ; il lance des sessions haiku et sonnet jetables.
        """)
    @Argument(help: "Pivot, puis les autres sessions.") var sessions: [String] = []
    @Option(name: .long, help: "Nom de la session fusionnée.") var name: String?
    @Option(name: .long, help: "Profil de la copie du pivot, si elle existe dans plusieurs profils.") var pivotProfile: String?
    @Flag(name: [.customLong("run")], help: "Fusionner (sinon : plan seulement).") var doRun = false
    @Flag(name: .long, help: "Ne pas compacter la session fusionnée.") var noCompact = false
    @Option(name: .long, help: "Consignes de compaction à la place des consignes par défaut.") var instructions: String?
    @Flag(name: .long, help: "Mettre à la corbeille les sessions autres que le pivot après la fusion.") var trash = false
    @Flag(name: .long, help: "Confirme la mise à la corbeille.") var yes = false
    @Flag(name: .long, help: "Lance le test de format sur des sessions jetables.") var selftest = false
    @Option(name: .long, help: "Profil du test de format.") var profile = "claude-2"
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
            print("Claude Code \(r["version"]?.stringValue ?? "?") : \(ok ? "fusion utilisable" : "ÉCHEC, ne pas fusionner")")
            if !ok { fail("test de format en échec", code: Exit.error) }
            return
        }
        guard sessions.count >= 2 else { fail("indiquer le pivot puis au moins une autre session", code: ExitCode.validationFailure.rawValue) }
        if trash && !yes { fail("--trash met des sessions à la corbeille : ajouter --yes", code: ExitCode.validationFailure.rawValue) }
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
        print("\nSession fusionnée : \(r["session"]?.stringValue ?? "?")\n  \(r["transcript"]?.stringValue ?? "")")
        for n in r["notes"]?.stringArray ?? [] { print("  · \(n)") }
        if let v = r["verification"]?.stringValue { print("\nVérification (haiku, reprise sans écriture) :\n\(v)") }
        if r["verification_wrote"]?.boolValue == true { print("  ! la vérification a modifié le transcript") }
        if let n = r["snapshots"]?.intValue, n > 0 { print("  ! \(n) instantané(s) de prompt système écrit(s) après la compaction") }
        let trashed = r["trashed"]?.stringArray ?? []
        if !trashed.isEmpty { print("À la corbeille : \(trashed.map { String($0.prefix(8)) }.joined(separator: " "))") }
        print("\nReprendre : \(r["resume_command"]?.stringValue ?? "")")
    }

    func printPlan(_ p: JSONValue) {
        print("Nouvelle session : profil \(p["profile"]?.stringValue ?? "?"), projet \(p["project"]?.stringValue ?? "?")"
              + (p["name"]?.stringValue.map { ", nommée « \($0) »" } ?? ""))
        print("Ordre (activité la plus ancienne d'abord) :")
        for (i, s) in (p["sources"]?.arrayValue ?? []).enumerated() {
            let ctx = s["context"]?.intValue.map { "contexte \($0 / 1000) k" } ?? "contexte inconnu"
            let title = s["title"]?.stringValue ?? ""
            print("  \(i + 1). \(s["session"]?.stringValue?.prefix(8) ?? "?") [\(s["profile"]?.stringValue ?? "")]"
                  + (s["pivot"]?.boolValue == true ? " (pivot)" : "")
                  + " · \(s["prompts"]?.intValue ?? 0) prompts · \(ctx)" + (title.isEmpty ? "" : " · « \(title.prefix(70)) »"))
        }
        print("Contexte cumulé, au plus : ~\((p["cumulative_tokens"]?.intValue ?? 0) / 1000) k tokens")
        if p["precompact_needed"]?.boolValue == true { print("  au-delà de ~850 k : les plus grosses sources seront d'abord compactées en copie") }
        for n in p["notes"]?.stringArray ?? [] { print("  · \(n)") }
        for x in p["problems"]?.stringArray ?? [] { print("  ✗ \(x)") }
        if p["selftest_ok"]?.boolValue != true {
            print("  ✗ test de format pas encore passé sur Claude Code \(p["claude_version"]?.stringValue ?? "?") : `agco merge --selftest`")
        }
        let trash = p["to_trash"]?.stringArray ?? []
        if !trash.isEmpty { print("Avec --trash : à la corbeille après la fusion : \(trash.map { String($0.prefix(8)) }.joined(separator: " "))") }
    }
}
