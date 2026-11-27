import AgtCore
import ArgumentParser
import Foundation
import GRDB

/// `agco bus where` : quelle session de ce Mac tient un fil, ce qui est déjà parti, et comment le reprendre
/// (écart 110, équivalent d'`agent-bus-where.sh`). Lecture seule.
struct BusWhereCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "where",
        abstract: "Où se traite un fil sur ce Mac : session qui le tient, réponses déjà parties, brief pour le reprendre.",
        discussion: """
        Retrouve le fil par son nom, un extrait du texte (--grep) ou son expéditeur (--from). Sans critère : les derniers
        fils où quelqu'un a écrit à ce Mac. Rien n'est modifié.

        Le tag #xxxxxxxx d'un message reçu désigne la session de l'expéditeur, sur son Mac, pas une session d'ici. Les
        traces lues ici, de la plus sûre à la plus faible : réservation du fil, message remis à une session, réponse
        partie d'une session, puis le dépôt du correspondant (une piste seulement).

        Verdict :
          VIVANT     une session ouverte tient le fil : y répondre, nulle part ailleurs (agco bus go <fil>).
          REPRENDRE  la session qui tient le fil est fermée : la rouvrir (agco bus go <fil>).
          ORPHELIN   aucune trace sûre : session neuve dans le bon dépôt, avec le brief (--brief).
        """)
    @Argument(help: "Fil, ou le début de son nom (#xxxxxxxx ou xxxxxxxx).") var thread: String?
    @Option(name: .long, help: "Extrait du texte d'un message du fil.") var grep: String?
    @Option(name: .long, help: "Expéditeur (identité, ou identité@dépôt).") var from: String?
    @Option(name: .long, help: "Bus (absent : tous les bus actifs).") var bus: String?
    @Option(name: .long, help: "Nombre de fils au plus.") var limit = 5
    @Option(name: .long, help: "Messages reçus repris dans le brief.") var last = 3
    @Flag(name: .long, help: "Afficher le brief à coller dans la session qui reprend le fil.") var brief = false
    @OptionGroup var opts: JSONOption

    struct Item: Encodable {
        var report: BusWhere.Report
        var brief: String
    }

    func run() throws {
        let buses = (daemonCall("bus.status")["buses"]?.arrayValue ?? [])
            .filter { bus == nil ? $0["enabled"]?.boolValue == true : $0["bus"]?.stringValue == bus }
            .compactMap { b -> (String, String)? in
                guard let name = b["bus"]?.stringValue, let id = b["identity"]?.stringValue, !id.isEmpty else { return nil }
                return (name, id)
            }
        if buses.isEmpty { fail(bus.map { "bus \($0) inconnu" } ?? "aucun bus actif : agco bus status", code: Exit.notFound) }
        let db = openReadOnly()
        let items: [Item] = try db.read { db in
            var out: [Item] = []
            for (name, identity) in buses {
                for t in try BusWhere.threads(db, bus: name, identity: identity, thread: thread, grep: grep, from: from, limit: limit) {
                    let r = try BusWhere.report(db, bus: name, identity: identity, thread: t, last: last)
                    out.append(Item(report: r, brief: BusWhere.brief(r)))
                }
            }
            return Array(out.sorted { ($0.report.received.last?.ts ?? 0) > ($1.report.received.last?.ts ?? 0) }.prefix(limit))
        }
        if opts.json { emitJSON("threads", items); return }
        if items.isEmpty { fail("aucun fil ne correspond" + (bus == nil ? " sur les bus actifs" : " sur le bus \(bus!)"), code: Exit.notFound) }
        for (n, i) in items.enumerated() {
            if n > 0 { print("") }
            print(Self.render(i.report))
            if brief || items.count == 1 && i.report.verdict == .orphan, !i.brief.isEmpty {
                print("\n── brief à coller dans la session qui reprend le fil ──")
                print(i.brief)
            }
        }
    }

    static func render(_ r: BusWhere.Report) -> String {
        let home = NSHomeDirectory()
        func short(_ s: String) -> String { String(s.prefix(8)) }
        func path(_ p: String?) -> String {
            guard let p else { return "?" }
            return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
        }
        func line(_ t: String) -> String {
            let first = t.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            return first.count > 100 ? String(first.prefix(99)) + "…" : first
        }
        var out = ["#\(r.thread)  \(r.bus)\(r.scope.map { " [\($0)]" } ?? "")  \(r.verdict.rawValue)"]
        if let m = r.received.last { out.append("  reçu     \(formatAgo(m.ts))  \(m.name) : \(line(m.text))") }
        if let m = r.replies.last {
            out.append("  répondu  \(formatAgo(m.ts))  \(line(m.text))" + (r.answered ? "" : "  (avant le dernier message)"))
        } else {
            out.append("  répondu  rien de ce Mac")
        }
        let shown = 5
        for c in r.candidates.prefix(shown) {
            let state = c.live ? "ouverte" : "fermée"
            out.append("  \(c.source.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) \(short(c.session))  \(state)  \(path(c.cwd))"
                       + (c.proven ? "" : "  (piste)"))
        }
        if r.candidates.count > shown { out.append("  … \(r.candidates.count - shown) autres traces (--json pour toutes)") }
        switch r.verdict {
        case .alive: out.append("  → y aller, répondre de là seulement : agco bus go \(r.thread)")
        case .resume: out.append("  → rouvrir la session \(short(r.session ?? "")) : agco bus go \(r.thread)")
        case .orphan: out.append("  → session neuve dans le bon dépôt, avec le brief : agco bus where \(r.thread) --brief")
        }
        return out.joined(separator: "\n")
    }
}
