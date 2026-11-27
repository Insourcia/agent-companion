import Foundation
import GRDB

/// Session à qui remettre un message direct de l'espace d'équipe : celle qui tient son fil, si elle est ouverte.
///
/// Deux preuves seulement, dans cet ordre : la session qui a réservé le fil (`bus_threads.claimed_by`), puis une
/// session de ce Mac qui a écrit dans le fil (l'étiquette `#<8 caractères>` de l'expéditeur, quand c'est
/// l'identité de ce Mac). Rien n'est déduit du dépôt du correspondant : sans preuve, le message reste dans l'app.
/// Une session fermée (absente de `live_processes`) ne reçoit rien, puisque son prochain tour n'arrivera peut-être
/// jamais.
public enum BusDelivery {
    public static func session(_ db: Database, bus: String, identity: String, thread: String) throws -> String? {
        try candidates(db, bus: bus, identity: identity, thread: thread).first { try live(db, $0) }
    }

    /// Sessions qui suivent un fil, la plus sûre d'abord : celles de ce Mac qui y ont écrit, de la plus récente à la
    /// plus ancienne, puis celle qui l'a réservé. Avoir écrit prime sur la réservation : une session qui a seulement
    /// relevé un message ne suit pas la conversation qu'une autre mène.
    static func candidates(_ db: Database, bus: String, identity: String, thread: String) throws -> [String] {
        var out: [String] = []
        let senders = try String.fetchAll(db, sql: """
            SELECT sender FROM bus_messages WHERE bus_id=? AND thread=? GROUP BY sender ORDER BY max(ts) DESC
            """, arguments: [bus, thread])
        for sender in senders {
            guard name(of: sender) == identity, let tag = tag(of: sender) else { continue }
            if let id = try String.fetchOne(db, sql: """
                SELECT id FROM sessions WHERE id LIKE ? || '%' ESCAPE '\\' AND deleted_at IS NULL
                ORDER BY last_message_at DESC LIMIT 1
                """, arguments: [likeLiteral(tag)]), !out.contains(id) {
                out.append(id)
            }
        }
        if let claimed = try String.fetchOne(db, sql: "SELECT claimed_by FROM bus_threads WHERE bus_id=? AND thread=?",
                                             arguments: [bus, thread]), !claimed.isEmpty, !out.contains(claimed) {
            out.append(claimed)
        }
        return out
    }

    static func live(_ db: Database, _ id: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM live_processes WHERE session_id=? LIMIT 1", arguments: [id]) == true
    }

    /// Dossier d'une session : celui de son processus s'il vit, sinon celui de son projet.
    static func cwd(_ db: Database, _ id: String) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT coalesce((SELECT cwd FROM live_processes WHERE session_id=s.id LIMIT 1), p.cwd)
            FROM sessions s LEFT JOIN projects p ON p.id=s.project_id WHERE s.id=?
            """, arguments: [id])
    }

    /// Fenêtre des messages qu'une session peut encore recevoir à son tour : au-delà, le message reste dans l'app.
    /// C'est le délai après lequel l'ancien bus rend un fil à tout le monde.
    public static let window: Int64 = 6 * 3_600_000

    /// Messages de l'espace d'équipe à remettre à `session` au tour qui commence, posés dans `room_inbox`. Rend le
    /// nombre de messages posés.
    ///
    /// La règle de l'ancien bus (`agent-bus-drain.sh`), reprise telle quelle :
    /// - une session ne reçoit que si son dépôt déclare un périmètre (`.agent-bus-scope`, `scopes` non nil), et
    ///   seulement les messages sans périmètre, à « all », ou à l'un des siens ;
    /// - un message adressé n'est traité que par une session : la première qui fait un tour réserve son fil
    ///   (`bus_threads.claimed_by`), et les suivants du fil lui reviennent (`session(_:bus:identity:thread:)`) ;
    /// - un fil réservé par une session fermée se reprend, un fil où ce Mac a déjà répondu ne se réserve plus, et un
    ///   fil que la réponse automatique a pris lui reste ;
    /// - une diffusion va à toutes les sessions, une fois chacune.
    public static func claim(_ db: Database, bus: String, identity: String, session: String, scopes: Set<String>?,
                             cwd: String? = nil, now: Int64 = nowMs()) throws -> Int {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.stream, m.seq, m.sender, m.recipient, m.thread, m.ts, m.text, m.scope, t.claimed_by
            FROM bus_messages m LEFT JOIN bus_threads t ON t.bus_id=m.bus_id AND t.thread=m.thread
            WHERE m.bus_id=? AND m.ts>=? AND (m.recipient=? OR m.recipient='all') AND m.thread IS NOT NULL
            ORDER BY m.ts, m.seq
            """, arguments: [bus, now - window, identity])
        var posted = 0
        var held: [String: Bool] = [:]
        for r in rows {
            let sender: String = r["sender"] ?? ""
            let thread: String = r["thread"]
            guard name(of: sender) != identity else { continue }
            let ref = "\(bus)/\(r["stream"] as String)/\(r["seq"] as Int64)"
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE session_id=? AND ref=?", arguments: [session, ref]) == true {
                continue
            }
            if (r["recipient"] as String?) != "all" {
                let mine: Bool
                if let known = held[thread] {
                    mine = known
                } else {
                    mine = try follows(db, bus: bus, identity: identity, thread: thread, holder: r["claimed_by"], session: session,
                                       scopes: scopes, scope: r["scope"], cwd: cwd)
                    held[thread] = mine
                    if mine {
                        try db.execute(sql: "UPDATE bus_threads SET claimed_by=? WHERE bus_id=? AND thread=?",
                                       arguments: [session, bus, thread])
                    }
                }
                guard mine else { continue }
            } else {
                guard let scopes, inScope(r["scope"], scopes) else { continue }
            }
            _ = try RoomInbox.post(db, room: "\(bus) #\(thread)", session: session,
                                   author: name(of: sender), text: r["text"] ?? "", now: r["ts"] ?? now, source: "bus", ref: ref)
            posted += 1
        }
        return posted
    }

    /// Vrai si `session` reçoit les messages de ce fil. Le fil passe avant le périmètre :
    /// 1. la session qui suit le fil (`candidates`, la première) le reçoit, quel que soit son périmètre ;
    /// 2. si celle-là est fermée, seule une session du même dossier le reprend, et le journal le dit (dossier
    ///    inconnu : comme un fil que personne ne suit) ;
    /// 3. un fil que personne ne suit garde la règle de l'ancien bus : périmètre déclaré, puis première session qui
    ///    fait un tour (`mayHold`).
    static func follows(_ db: Database, bus: String, identity: String, thread: String, holder: String?, session: String,
                        scopes: Set<String>?, scope: String?, cwd: String?) throws -> Bool {
        if let first = try candidates(db, bus: bus, identity: identity, thread: thread).first {
            if first == session { return true }
            if try live(db, first) { return false }
            // Dossier inconnu (session absente de l'index) : rien ne restreint, la règle du fil sans suivi s'applique.
            if let theirs = try self.cwd(db, first).map({ ($0 as NSString).standardizingPath }) {
                guard let cwd, (cwd as NSString).standardizingPath == theirs else { return false }
                AgtLog.shared.info("espace : fil #\(thread) remis à \(session.prefix(8)) (même dossier), sa session \(first.prefix(8)) est fermée")
                return true
            }
        }
        guard let scopes, inScope(scope, scopes) else { return false }
        return try mayHold(db, bus: bus, identity: identity, thread: thread, holder: holder, session: session)
    }

    /// Vrai si `session` peut tenir ce fil : il est à elle, ou à personne, ou à une session fermée, sans réponse de ce
    /// Mac ni réponse automatique.
    static func mayHold(_ db: Database, bus: String, identity: String, thread: String, holder: String?,
                        session: String) throws -> Bool {
        if holder == session { return true }
        if let holder, !holder.isEmpty,
           try Bool.fetchOne(db, sql: "SELECT 1 FROM live_processes WHERE session_id=? LIMIT 1", arguments: [holder]) == true {
            return false
        }
        if try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_autoreplies WHERE bus_id=? AND thread=? LIMIT 1",
                             arguments: [bus, thread]) == true { return false }
        let senders = try String.fetchAll(db, sql: "SELECT DISTINCT sender FROM bus_messages WHERE bus_id=? AND thread=?",
                                          arguments: [bus, thread])
        return !senders.contains { name(of: $0) == identity }
    }

    static func inScope(_ scope: String?, _ mine: Set<String>) -> Bool {
        guard let scope, !scope.isEmpty, scope != "all" else { return true }
        return mine.contains(scope)
    }

    /// Périmètres que déclare le dépôt de `cwd` : le premier `.agent-bus-scope` en remontant, commentaires `#` ôtés,
    /// valeurs séparées par des blancs ou des virgules. nil quand rien n'est déclaré : une session qui ignore son
    /// périmètre ne reçoit rien, pas même un message sans périmètre.
    public static func scopes(from cwd: String?) -> Set<String>? {
        declaredScopes(from: cwd).map(Set.init)
    }

    /// Les mêmes, dans l'ordre du fichier : le premier est le périmètre d'un envoi qui n'en précise pas
    /// (`agco bus send`, comme `agent-bus-say.sh`).
    public static func declaredScopes(from cwd: String?) -> [String]? {
        guard let cwd, !cwd.isEmpty else { return nil }
        // Chemins en texte : pour « / », `URL.deletingLastPathComponent` rend « /.. », et la remontée ne finirait pas.
        var dir = (cwd as NSString).standardizingPath
        while true {
            let f = (dir as NSString).appendingPathComponent(".agent-bus-scope")
            if FileManager.default.fileExists(atPath: f) {
                guard let raw = try? String(contentsOfFile: f, encoding: .utf8) else { return nil }
                var vals: [String] = []
                for line in raw.split(separator: "\n") {
                    let kept = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                    for v in kept.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init) where !vals.contains(v) {
                        vals.append(v)
                    }
                }
                return vals.isEmpty ? nil : vals
            }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { return nil }
            dir = parent
        }
    }

    /// Périmètre d'un envoi : celui donné, sinon le premier que déclare le dépôt d'où l'on écrit, comme
    /// `agent-bus-say.sh`. Sans périmètre, un message va à la première session du destinataire qui relève, quelle
    /// qu'elle soit. Diffuser à tous reste possible : `--scope all`. L'avertissement ne vaut que pour un envoi
    /// depuis un dépôt, hors d'un fil : une réponse dans un fil va à la session qui le tient, et l'app n'a pas de dépôt.
    public static func sendScope(_ given: String?, cwd: String?, thread: String?) -> (scope: String?, note: String?) {
        if let given, !given.isEmpty { return (given, nil) }
        if let first = declaredScopes(from: cwd)?.first {
            return (first, "[agco] périmètre pris du dépôt : [\(first)] (--scope all pour tout le monde)")
        }
        guard cwd?.isEmpty == false, thread?.isEmpty != false else { return (nil, nil) }
        return (nil, "[agco] ATTENTION : message sans périmètre, et ce dépôt n'en déclare aucun : il ira à la première "
            + "session du destinataire qui relève, quelle qu'elle soit. Préciser --scope <slug>, ou --scope all.")
    }

    /// « identité@dépôt#session » → identité.
    static func name(of sender: String) -> String { String(sender.prefix { $0 != "@" && $0 != "#" }) }

    /// « identité@dépôt#session » → session, si elle y est.
    static func tag(of sender: String) -> String? {
        guard let h = sender.lastIndex(of: "#") else { return nil }
        let t = String(sender[sender.index(after: h)...])
        return t.isEmpty ? nil : t
    }
}
