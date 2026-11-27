import AgtCore
import ArgumentParser
import Foundation

struct EnvoiCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "envoi",
        abstract: "Envoyer une session à un collègue par l'espace ; reprendre une session reçue, ou recevoir un fichier.",
        discussion: """
        Le transcript part chiffré pour les Mac du collègue, secrets masqués après relecture, avec la branche et le dernier
        commit : jamais un fichier du dépôt, le code passe par git. Le collègue reprend la session dans son profil et son
        clone, sous son propre compte. Un envoi est annoncé par un message du bus qui porte « envoi:<id> ».
        """,
        subcommands: [EnvoiSessionCommand.self, EnvoiPushCommand.self, EnvoiShowCommand.self, EnvoiResumeCommand.self, EnvoiReceiveCommand.self])
}

/// Bus de l'équipe : celle nommée, sinon la seule. `teams` : `[{bus, nom}]`.
func envoiBus(_ equipe: String?, teams: [JSONValue]) -> String {
    let all = teams.compactMap { t -> (bus: String, name: String)? in
        guard let b = t["bus"]?.stringValue else { return nil }
        return (b, t["nom"]?.stringValue ?? b)
    }
    let matches = equipe.map { e in all.filter { $0.name.lowercased() == e.lowercased() || $0.bus == e || $0.bus == "espace-\(e)" } } ?? all
    guard matches.count == 1 else {
        let list = all.map(\.name).joined(separator: ", ")
        fail(all.isEmpty ? "aucune équipe de l'espace joignable (Réglages › Espace)"
             : equipe == nil ? "plusieurs équipes, préciser --equipe : \(list)" : "équipe « \(equipe!) » introuvable : \(list)", code: Exit.notFound)
    }
    return matches[0].bus
}

/// Équipes connectées de ce Mac, comme bus.
func espaceTeamBuses() -> [JSONValue] {
    (daemonCall("espace.status")["espaces"]?.arrayValue ?? []).flatMap { s in
        (s["teams"]?.arrayValue ?? []).compactMap { t -> JSONValue? in
            guard let id = t["id"]?.stringValue else { return nil }
            return ["bus": .string("espace-\(id)"), "nom": t["name"] ?? .string(id)]
        }
    }
}

struct EnvoiTeamOption: ParsableArguments {
    @Option(name: .long, help: "Équipe : nom ou identifiant (facultatif s'il n'y en a qu'une).") var equipe: String?
}

/// Envoi reçu : la seule équipe qui le connaît, ou celle nommée.
func envoiOpen(_ id: String, _ team: EnvoiTeamOption) -> (bus: String, info: JSONValue) {
    let teams = espaceTeamBuses()
    let buses = team.equipe == nil ? teams.compactMap { $0["bus"]?.stringValue } : [envoiBus(team.equipe, teams: teams)]
    var lastError = "aucune équipe de l'espace joignable"
    for b in buses {
        do { return (b, try AgtClient().call("envoi.ouvrir", ["bus": .string(b), "id": .string(id)], timeout: 600)) }
        catch { lastError = "\(error)" }
    }
    fail(lastError, code: Exit.notFound)
}

struct EnvoiSessionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "session",
        abstract: "Relire puis envoyer une session à un collègue (secrets masqués, état git vérifié).")
    @Argument(help: "Session (identifiant ou préfixe).") var session: String
    @Option(name: .customLong("a"), help: "Destinataire : nom court sur le bus de l'équipe.") var to: String
    @Option(name: .long, help: "Mot pour le collègue.") var note: String?
    @Flag(name: .customLong("masquer-douteux"), help: "Masquer aussi les chaînes douteuses signalées.") var maskDoubtful = false
    @Flag(name: .customLong("oui"), help: "Envoyer sans demander (relecture faite).") var yes = false
    @OptionGroup var team: EnvoiTeamOption
    @OptionGroup var opts: JSONOption

    func run() throws {
        if !yes, isatty(0) == 0 { fail("relecture requise : --oui hors d'un terminal", code: ExitCode.validationFailure.rawValue) }
        let prep = daemonCallLong("envoi.preparer", ["session": .string(session), "masquer_douteux": .bool(maskDoubtful)])
        let bus = envoiBus(team.equipe, teams: prep["equipes"]?.arrayValue ?? [])
        if !yes || !opts.json { Self.review(prep) }
        if !yes {
            FileHandle.standardError.write("\nEnvoyer à \(to) ? (o/N) ".data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" || a == "y" else { print("rien n'a été envoyé"); return }
        }
        var p: [String: JSONValue] = ["preparation": prep["preparation"] ?? .null, "bus": .string(bus), "a": .string(to)]
        if let note { p["note"] = .string(note) }
        let r = daemonCallLong("envoi.envoyer", .object(p))
        if opts.json { printJSON(r); return }
        print("Envoyé : \(r["sortie"]?.stringValue ?? "") (envoi:\(r["id"]?.stringValue ?? "?"))")
    }

    static func review(_ p: JSONValue) {
        let size = ByteCountFormatter.string(fromByteCount: p["taille"]?.intValue ?? 0, countStyle: .file)
        print("Session « \(p["titre"]?.stringValue ?? "?") » : \(p["fichiers"]?.intValue ?? 0) fichier(s), \(size)")
        if p["en_cours"]?.boolValue == true { print("  ⚠ session en cours : l'envoi part tel que le transcript est maintenant") }
        if let g = p["git"], g != .null {
            print("  dépôt \(g["remote"]?.stringValue ?? "sans remote"), branche \(g["branche"]?.stringValue ?? "détachée")")
            if g["pousse"]?.boolValue != true {
                let ahead = g["en_avance"]?.intValue ?? 0
                print(g["amont"] == nil ? "  ⚠ branche jamais poussée : agco envoi pousser \(p["session"]?.stringValue ?? "")"
                      : "  ⚠ \(ahead) commit(s) pas encore poussé(s) : agco envoi pousser \(p["session"]?.stringValue ?? "")")
            }
            let dirty = g["nb_modifies"]?.intValue ?? 0
            if dirty > 0 { print("  ⚠ \(dirty) fichier(s) modifié(s) non commité(s) : ils ne partent pas") }
        } else {
            print("  dossier hors d'un dépôt git : le collègue choisira où la reprendre")
        }
        let masked = p["masques"]?.arrayValue ?? []
        print("Masqués : \(p["nb_masques"]?.intValue ?? 0)")
        for m in masked.prefix(20) { print("  · \(m["sorte"]?.stringValue ?? "") : \(m["extrait"]?.stringValue ?? "")") }
        let doubtful = p["douteux"]?.arrayValue ?? []
        print("Douteux (laissés tels quels, --masquer-douteux pour les masquer) : \(p["nb_douteux"]?.intValue ?? 0)")
        for m in doubtful.prefix(20) { print("  · \(m["extrait"]?.stringValue ?? "")") }
    }
}

struct EnvoiPushCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pousser", abstract: "Pousser la branche de la session avant de l'envoyer.")
    @Argument(help: "Session (identifiant ou préfixe).") var session: String
    func run() throws {
        let r = daemonCallLong("envoi.pousser", ["session": .string(session)])
        print(r["sortie"]?.stringValue ?? "poussé")
    }
}

struct EnvoiShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ouvrir", abstract: "Voir ce qu'un envoi reçu contient, sans le reprendre.")
    @Argument(help: "Identifiant de l'envoi (envoi:<id> dans le message).") var id: String
    @OptionGroup var team: EnvoiTeamOption
    @OptionGroup var opts: JSONOption
    func run() throws {
        let (_, i) = envoiOpen(id.replacingOccurrences(of: "envoi:", with: ""), team)
        if opts.json { printJSON(i); return }
        print("\(i["type"]?.stringValue ?? "?") « \(i["nom"]?.stringValue ?? "?") » de \(i["de"]?.stringValue ?? "?")\(i["note"]?.stringValue.map { " : \($0)" } ?? "")")
        if let s = i["session"] {
            if let g = s["git"] { print("  dépôt \(g["remote"]?.stringValue ?? "?"), branche \(g["branche"]?.stringValue ?? "non poussée")") }
            let clones = i["dossiers"]?.stringArray ?? []
            print(clones.isEmpty ? "  aucun clone connu sur ce Mac (suggestion : \(i["suggestion"]?.stringValue ?? "?"), --cloner)" : "  clones : \(clones.joined(separator: ", "))")
            print("  profils : \((i["profils"]?.arrayValue ?? []).compactMap { $0["nom"]?.stringValue }.joined(separator: ", "))")
        }
        if let r = i["recu"] { print("  déjà reçu : \(r["commande"]?.stringValue ?? r["chemin"]?.stringValue ?? "")") }
    }
}

struct EnvoiResumeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reprendre",
        abstract: "Importer une session reçue dans un profil et son clone du dépôt, puis l'ouvrir.")
    @Argument(help: "Identifiant de l'envoi.") var id: String
    @Option(name: .long, help: "Profil Claude Code (dossier ou nom ; le seul actif par défaut).") var profil: String?
    @Option(name: .long, help: "Clone du dépôt (le seul connu par défaut), ou dossier où cloner avec --cloner.") var dossier: String?
    @Flag(name: .long, help: "Cloner le dépôt dans --dossier.") var cloner = false
    @Flag(name: .long, help: "Ouvrir la session dans un nouvel onglet du terminal.") var ouvrir = false
    @OptionGroup var team: EnvoiTeamOption
    @OptionGroup var opts: JSONOption
    func run() throws {
        let clean = id.replacingOccurrences(of: "envoi:", with: "")
        let (bus, i) = envoiOpen(clean, team)
        guard i["type"]?.stringValue == "session" else { fail("cet envoi est un fichier : agco envoi recevoir \(clean)", code: Exit.error) }
        let profiles = i["profils"]?.arrayValue ?? []
        guard let profile = profil ?? (profiles.count == 1 ? profiles[0]["dossier"]?.stringValue : nil) else {
            fail("préciser --profil : \(profiles.compactMap { $0["nom"]?.stringValue }.joined(separator: ", "))", code: Exit.error)
        }
        let clones = i["dossiers"]?.stringArray ?? []
        guard let dir = dossier ?? (cloner ? i["suggestion"]?.stringValue : clones.count == 1 ? clones[0] : nil) else {
            fail(clones.isEmpty ? "aucun clone connu : --dossier <clone>, ou --cloner [--dossier <où>]" : "préciser --dossier : \(clones.joined(separator: ", "))", code: Exit.error)
        }
        let r = daemonCallLong("envoi.reprendre", ["bus": .string(bus), "id": .string(clean), "profil": .string(profile),
                                                   "dossier": .string(URL(fileURLWithPath: (dir as NSString).expandingTildeInPath).path),
                                                   "cloner": .bool(cloner), "ouvrir": .bool(ouvrir)])
        if opts.json { printJSON(r); return }
        print("Session importée dans \(r["profil"]?.stringValue ?? "?") (\(r["action"]?.stringValue ?? "")), dossier \(r["dossier"]?.stringValue ?? "?")")
        for n in r["git"]?.stringArray ?? [] { print("  git : \(n)") }
        if let e = r["erreur_ouverture"]?.stringValue { print("  ouverture impossible : \(e)") }
        print(r["commande"]?.stringValue ?? "")
    }
}

struct EnvoiReceiveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "recevoir", abstract: "Enregistrer un fichier déposé pour soi (Téléchargements par défaut).")
    @Argument(help: "Identifiant de l'envoi.") var id: String
    @Option(name: .shortAndLong, help: "Dossier ou chemin de destination.") var output: String?
    @OptionGroup var team: EnvoiTeamOption
    func run() throws {
        let clean = id.replacingOccurrences(of: "envoi:", with: "")
        let (bus, i) = envoiOpen(clean, team)
        guard i["type"]?.stringValue == "fichier" else { fail("cet envoi est une session : agco envoi reprendre \(clean)", code: Exit.error) }
        var p: [String: JSONValue] = ["bus": .string(bus), "id": .string(clean)]
        if let output { p["destination"] = .string(URL(fileURLWithPath: (output as NSString).expandingTildeInPath).path) }
        let r = daemonCallLong("envoi.recevoir", .object(p))
        print("Reçu de \(r["de"]?.stringValue ?? "?") : \(r["chemin"]?.stringValue ?? "?")")
    }
}
