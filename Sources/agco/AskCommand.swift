import AgtCore
import ArgumentParser
import Foundation

/// `agco demander` : une question à une session, ouverte, endormie ou ancienne, sans la réveiller ni écrire
/// dans son transcript (même chose que « Demander à cette session… » dans l'app).
struct AskCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "demander",
        abstract: "Pose une question à une session sans la réveiller ni la modifier (aucun outil, réponse depuis son contexte).")
    @Argument(help: "Session (identifiant ou préfixe), ou @collègue pour la session d'un collègue invitée dans une salle.") var session: String
    @Argument(help: "Question.") var question: String
    @Option(name: .long, help: "Plafond de la question en dollars au tarif API. Par défaut : 2 $, ou 1,25 × l'estimation pour une grosse session.") var budget: Double?
    @Flag(name: .long, help: "Afficher l'estimation du coût sans rien poser.") var estimation = false
    @Option(name: .long, help: "Salle de la session @collègue (par défaut : celle dont cette session est l'animatrice).") var salle: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        if session.hasPrefix("@") { askColleague(); return }
        let e = daemonCall("sessions.ask.estimate", ["id": .string(session)])
        if estimation {
            if opts.json { printJSON(e); return }
            print(Self.estimateLine(e))
            return
        }
        var p: [String: JSONValue] = ["id": .string(session), "question": .string(question)]
        if let budget { p["max_usd"] = .double(budget) }
        let r = daemonCallLong("sessions.ask", .object(p))
        if opts.json { printJSON(r); return }
        print(r["answer"]?.stringValue ?? "")
        let cost = r["cost_usd"]?.doubleValue.map { String(format: "%.2f $ au tarif API", $0) } ?? "coût inconnu"
        print("\n— \(cost), \(Int(r["seconds"]?.doubleValue ?? 0)) s")
    }

    /// Session d'un collègue invitée dans une salle : la question part par l'espace, la réponse revient de son Mac.
    func askColleague() {
        var p: [String: JSONValue] = ["a": .string(String(session.dropFirst())), "question": .string(question)]
        if let salle { p["salle"] = .string(salle) } else if let id = currentSessionID(openReadOnly()) { p["animatrice"] = .string(id) }
        let r = daemonCallLong("rooms.ask.remote", .object(p))
        if opts.json { printJSON(r); return }
        print(r["answer"]?.stringValue ?? "")
    }

    static func estimateLine(_ e: JSONValue) -> String {
        let k = (e["context_tokens"]?.intValue ?? 0) / 1000
        let usd = e["estimate_usd"]?.doubleValue.map { String(format: "%.2f $", $0) } ?? "?"
        let warm = e["warm"]?.boolValue == true
        return "contexte : \(k) k jetons (\(e["model"]?.stringValue ?? "modèle inconnu")) · "
            + (warm ? "copie encore en cache : quelques centimes" : "première question : \(usd) au plus au tarif API, les suivantes dans l'heure bien moins")
    }
}
