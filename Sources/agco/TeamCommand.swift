import AgtCore
import ArgumentParser
import Foundation
import GRDB

struct TeamCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "team",
        abstract: "Équipe : savoir qu'un collègue traite le même sujet (étape d'observation, rien n'est affiché).",
        discussion: """
        Chaque session vivante d'un dépôt suivi publie une carte (dépôt, branche, titre, résumé masqué, fichiers modifiés,
        ticket, état) dans le seau du bus d'équipe ; jamais de transcript. Les cartes des collègues sont rapprochées des
        tiennes sur ce Mac, et le bilan dit combien de paires et lesquelles. Désactivé par défaut (agco team set --on).
        Les dépôts suivis viennent de l'espace d'équipe, décrit dans le seau (agco team espace).
        """,
        subcommands: [TeamReportCommand.self, TeamStatusCommand.self, TeamSpaceCommand.self, TeamSetCommand.self, TeamCardCommand.self,
                      TeamDiscreetCommand.self, TeamVerdictCommand.self, TeamBucketCommand.self],
        defaultSubcommand: TeamReportCommand.self)
}

struct TeamReportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "report", abstract: "Bilan des rapprochements de la semaine.")
    @Option(name: .long, help: "Nombre de jours.") var days = 7
    @OptionGroup var opts: JSONOption
    func run() throws {
        let db = openReadOnly()
        let r = try db.read { try TeamReport.load($0, days: days) }
        if opts.json { printJSON(try JSONValue.from(r)); return }
        r.render().forEach { print($0) }
    }
}

struct TeamStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Réglages et état de la publication.")
    @OptionGroup var opts: JSONOption
    func run() throws {
        let st = daemonCall("team.status")
        if opts.json { printJSON(st); return }
        let s = st["settings"]
        let labels = ["desactive": "désactivée", "sans_bus": "aucun bus", "seau_absent": "seau absent", "injoignable": "injoignable", "actif": "active"]
        let state = st["state"]?.stringValue ?? "?"
        print("Équipe \(labels[state] ?? state)\(st["detail"]?.stringValue.map { " : \($0)" } ?? "")")
        print("  nom affiché : \(s?["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "(identité du bus)")")
        print("  bus : \(s?["bus"]?.stringValue ?? "premier bus d'équipe actif")\(st["bus"]?.stringValue.map { " → \($0)" } ?? "")  · seau \(st["bucket"]?.stringValue ?? "?")  · identité \(st["identity"]?.stringValue ?? "?")")
        if let space = st["space"]?.stringValue { print("  espace : \(space)") }
        let rules = st["rules"]?.stringArray ?? []
        print("  dépôts suivis : \(rules.isEmpty ? "aucun" : rules.joined(separator: ", "))")
        let local = s?["repos"]?.stringArray ?? []
        if !local.isEmpty { print("  ajouts de ce Mac : \(local.joined(separator: ", "))") }
        print("  sessions discrètes : \(s?["discreet"]?.stringArray.count ?? 0)")
        print("  cartes publiées : \(st["published"]?.intValue ?? 0) · collègues vus : \(st["colleagues"]?.intValue ?? 0)"
              + (st["lastSync"]?.intValue.map { " · dernier passage \(formatAgo($0))" } ?? ""))
    }
}

struct TeamSetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set", abstract: "Réglages de l'équipe.")
    @Flag(name: .long, help: "Activer la publication et le rapprochement.") var on = false
    @Flag(name: .long, help: "Désactiver (les cartes publiées sont retirées du seau).") var off = false
    @Option(name: .long, help: "Nom affiché aux collègues.") var name: String?
    @Option(name: .long, help: "Bus qui porte le seau (vide : le premier bus d'équipe actif).") var bus: String?
    @Option(name: .long, help: "Suivre en plus sur ce Mac : URL du remote, dossier d'un dépôt, ou espace de noms (gitlab.com/groupe).") var addRepo: [String] = []
    @Option(name: .long, help: "Retirer un ajout de ce Mac (les règles de l'espace se changent par agco team espace --modifier).") var removeRepo: [String] = []
    func run() throws {
        if on && off { fail("--on ou --off, pas les deux", code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = [:]
        if on { p["enabled"] = true }
        if off { p["enabled"] = false }
        if let name { p["name"] = .string(name) }
        if let bus { p["bus"] = .string(bus) }
        if !addRepo.isEmpty || !removeRepo.isEmpty {
            var repos = daemonCall("team.status")["settings"]?["repos"]?.stringArray ?? []
            for r in addRepo {
                guard let n = teamRule(r) else { fail("dépôt illisible : \(r) (ni URL de remote, ni dossier d'un dépôt avec remote, ni hôte/groupe)", code: Exit.error) }
                if !repos.contains(n) { repos.append(n) }
            }
            for r in removeRepo {
                let n = teamRule(r) ?? r
                repos.removeAll { $0 == n }
            }
            p["repos"] = .array(repos.map { .string($0) })
        }
        guard !p.isEmpty else { fail("rien à changer (voir agco team set --help)", code: ExitCode.validationFailure.rawValue) }
        let s = daemonCall("team.set", .object(p))
        let local = s["repos"]?.stringArray ?? []
        print("Équipe \(s["enabled"]?.boolValue == true ? "activée" : "désactivée") · ajouts de ce Mac : \(local.isEmpty ? "aucun" : local.joined(separator: ", "))")
    }
}

/// Règle de dépôt : une URL de remote, un espace de noms (`gitlab.com/acme`), ou le remote `origin` du dépôt
/// d'un dossier.
func teamRule(_ s: String) -> String? {
    let path = (s as NSString).expandingTildeInPath
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", path, "remote", "get-url", "origin"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? TeamRepo.normalize(String(decoding: d, as: UTF8.self)) : nil
    }
    return TeamRules.normalize(s)
}

struct TeamSpaceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "espace", abstract: "Espace d'équipe : description, membres, création, modification, accès.",
        discussion: """
        L'espace, c'est le seau du bus d'équipe et sa description (nom, règles de dépôts) rangée dans le seau : un \
        collègue qui rejoint n'a qu'à choisir le bus et activer l'équipe (agco team set --on). Une règle est une URL de \
        dépôt, ou un espace de noms qui suit tous les dépôts du groupe, sous-groupes compris (gitlab.com/acme).

        Exemples :
          agco team espace
          agco team espace --creer --nom Acme --depot gitlab.com/acme
          agco team espace --modifier --nom "Acme" --depot gitlab.com/acme
          agco team espace --verifier
        """)
    @Flag(name: .long, help: "Créer l'espace (et le seau s'il manque).") var creer = false
    @Flag(name: .long, help: "Modifier le nom ou les règles (--depot remplace toutes les règles).") var modifier = false
    @Flag(name: .long, help: "Vérifier l'accès : écrire, relire et purger une clé d'essai.") var verifier = false
    @Option(name: .long, help: "Nom de l'espace (par défaut à la création : le nom du bus).") var nom: String?
    @Option(name: .long, help: "Règle de dépôt : URL, dossier d'un dépôt, ou espace de noms hôte/groupe. Répétable.") var depot: [String] = []
    @OptionGroup var opts: JSONOption

    func run() throws {
        if [creer, modifier, verifier].filter({ $0 }).count > 1 {
            fail("--creer, --modifier ou --verifier : un seul à la fois", code: ExitCode.validationFailure.rawValue)
        }
        let rules = depot.map { r -> String in
            guard let n = teamRule(r) else { fail("règle illisible : \(r) (attendu hôte/groupe, URL de dépôt ou dossier d'un dépôt)", code: ExitCode.validationFailure.rawValue) }
            return n
        }
        if creer {
            guard !rules.isEmpty else { fail("au moins une règle attendue : --depot gitlab.com/groupe", code: ExitCode.validationFailure.rawValue) }
            let busName = daemonCall("team.space")["bus"]?.stringValue ?? ""
            let name = nom ?? busName.prefix(1).uppercased() + busName.dropFirst()
            let r = daemonCall("team.space.create", ["name": .string(name), "repos": .array(rules.map { .string($0) })])
            if opts.json { printJSON(r); return }
            print("Espace « \(name) » créé sur le bus \(r["bus"]?.stringValue ?? "?") (seau \(r["bucket"]?.stringValue ?? "?")).")
            print("Pour y participer sur ce Mac : agco team set --on")
            return
        }
        if modifier {
            guard nom != nil || !rules.isEmpty else { fail("rien à changer : --nom ou --depot", code: ExitCode.validationFailure.rawValue) }
            var p: [String: JSONValue] = [:]
            if let nom { p["name"] = .string(nom) }
            if !rules.isEmpty { p["repos"] = .array(rules.map { .string($0) }) }
            let r = daemonCall("team.space.update", .object(p))
            if opts.json { printJSON(r); return }
            print("Espace modifié sur le bus \(r["bus"]?.stringValue ?? "?").")
            return
        }
        if verifier {
            let r = daemonCall("team.space.check")
            if opts.json { printJSON(r); return }
            func ok(_ k: String) -> String { r[k]?.boolValue == true ? "ok" : "échec" }
            var parts = ["écriture \(ok("write"))", "relecture \(ok("read"))", "nettoyage \(ok("cleaned"))"]
            if let ms = r["latency_ms"]?.intValue { parts.append("\(ms) ms") }
            if let h = r["ttl_hours"]?.doubleValue { parts.append("entrées gardées \(Int(h.rounded())) h") }
            if let n = r["history"]?.intValue { parts.append("historique \(n)") }
            print("Accès au seau \(r["bucket"]?.stringValue ?? "?") du bus \(r["bus"]?.stringValue ?? "?") : \(parts.joined(separator: " · "))")
            if let e = r["error"]?.stringValue { print("  \(e)") }
            if r["ok"]?.boolValue != true { Foundation.exit(Exit.error) }
            return
        }
        let v = daemonCall("team.space")
        if opts.json { printJSON(v); return }
        Self.render(v).forEach { print($0) }
    }

    static func render(_ v: JSONValue) -> [String] {
        let state = v["state"]?.stringValue ?? "?"
        let bus = v["bus"]?.stringValue ?? "aucun bus"
        let bucket = v["bucket"]?.stringValue ?? "?"
        var out: [String] = []
        switch state {
        case "sans_bus":
            return ["Aucun bus d'équipe actif\(v["detail"]?.stringValue.map { " (\($0))" } ?? "") : activer le bus dans la vue Fils de l'app (agco bus)."]
        case "seau_absent":
            return ["Pas encore d'espace sur le bus \(bus) : le seau \(bucket) n'existe pas.",
                    "Le créer : agco team espace --creer --nom <nom> --depot <hôte/groupe>"]
        case "injoignable":
            return ["Bus \(bus) injoignable\(v["detail"]?.stringValue.map { " : \($0)" } ?? "")."]
        case "sans_espace":
            out.append("Le seau \(bucket) du bus \(bus) existe mais l'espace n'est pas décrit\(v["detail"]?.stringValue.map { " (\($0))" } ?? "").")
            out.append("Le décrire : agco team espace --creer --nom <nom> --depot <hôte/groupe>")
        case "illisible":
            out.append("Espace du bus \(bus) : \(v["detail"]?.stringValue ?? "description illisible").")
        default:
            let s = v["space"]
            out.append("Espace « \(s?["name"]?.stringValue ?? "?") » sur le bus \(bus) (seau \(bucket))")
            out.append("  règles : \(s?["repos"]?.stringArray.joined(separator: ", ") ?? "")")
            var line = "  créé par \(s?["created_by"]?.stringValue ?? "?") le \(s?["created_at"]?.intValue.map(formatAgo) ?? "?")"
            if let e = s?["edition"]?.intValue, e > 1 {
                line += " · modifié par \(s?["updated_by"]?.stringValue ?? "?") le \(s?["updated_at"]?.intValue.map(formatAgo) ?? "?") (édition \(e))"
            }
            out.append(line)
        }
        let members = v["members"]?.arrayValue ?? []
        if !members.isEmpty {
            out.append("  membres :")
            for m in members {
                var parts = ["\(m["name"]?.stringValue ?? "?")\(m["me"]?.boolValue == true ? " (toi)" : "")"]
                if let t = m["last_seen"]?.intValue { parts.append("vu le \(formatAgo(t))") }
                let n = m["cards"]?.intValue ?? 0
                parts.append("\(n) carte\(n > 1 ? "s" : "")")
                if let ver = m["version"]?.stringValue { parts.append(ver) }
                out.append("    " + parts.joined(separator: " · "))
            }
        }
        let me = v["me"]
        let local = me?["local_rules"]?.stringArray ?? []
        out.append("  ce Mac : \(me?["enabled"]?.boolValue == true ? "participe" : "ne participe pas (agco team set --on)")"
                   + " · \(me?["published"]?.intValue ?? 0) carte(s) publiée(s)"
                   + (local.isEmpty ? "" : " · ajouts locaux : \(local.joined(separator: ", "))"))
        return out
    }
}

struct TeamCardCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "card", abstract: "Carte qu'une session publierait, à relire avant le premier envoi.")
    @Argument(help: "Session (identifiant ou préfixe).") var session: String
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("team.preview", ["session": .string(session)])
        if opts.json { printJSON(r); return }
        let reasons = r["reasons"]?.stringArray ?? []
        print(reasons.isEmpty ? "Cette carte est publiée :" : "Cette carte n'est pas publiée (\(reasons.joined(separator: " ; "))) :")
        if let c = r["card"], c != .null { printJSON(c) } else { print("(aucune carte)") }
    }
}

struct TeamDiscreetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "discreet", abstract: "Rendre une session discrète : sa carte n'est pas publiée.")
    @Argument(help: "Session (identifiant ou préfixe).") var session: String
    @Flag(name: .long, help: "La rendre de nouveau visible.") var off = false
    func run() throws {
        let r = daemonCall("team.discreet", ["session": .string(session), "discreet": .bool(!off)])
        print("\(r["session"]?.stringValue?.prefix(8) ?? "") : \(off ? "visible de l'équipe" : "discrète, sa carte quitte le seau au prochain passage")")
    }
}

struct TeamVerdictCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "verdict", abstract: "Dire si un rapprochement était un vrai doublon.")
    @Argument(help: "Numéro du rapprochement (agco team report).") var id: Int64
    @Argument(help: "vrai, faux ou aucun.") var verdict: String
    func run() throws {
        guard ["vrai", "faux", "aucun"].contains(verdict) else { fail("avis attendu : vrai, faux ou aucun", code: ExitCode.validationFailure.rawValue) }
        _ = daemonCall("team.verdict", ["id": .int(id), "verdict": .string(verdict)])
        print("#\(id) : \(verdict)")
    }
}

struct TeamBucketCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "seau", abstract: "Seau des cartes sur le bus choisi : état, ou création.")
    @Flag(name: .long, help: "Créer le seau s'il manque (TTL 72 h, une valeur par clé).") var creer = false
    func run() throws {
        if creer {
            let r = daemonCall("team.bucket.create")
            print("Seau \(r["bucket"]?.stringValue ?? "?") prêt sur le bus \(r["bus"]?.stringValue ?? "?").")
        } else {
            let st = daemonCall("team.status")
            let state = st["state"]?.stringValue ?? "?"
            print("Seau \(st["bucket"]?.stringValue ?? "?") sur \(st["bus"]?.stringValue ?? "aucun bus") : \(state == "seau_absent" ? "absent (agco team seau --creer)" : state)")
        }
    }
}
