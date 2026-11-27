import Foundation
import GRDB

/// Réponses automatiques du bus d'équipe.
///
/// Un message adressé à ce poste arrive sur un fil. La session rattachée au fil peut répondre d'elle-même,
/// sans être réveillée ni rien exécuter : sa réponse est rédigée par « Demander à cette session… » (une copie
/// sans outils). Réglage par session, désactivé par défaut :
/// - `draft` : le brouillon attend dans la vue Fils, l'utilisateur le relit puis l'envoie ;
/// - `direct` : session « de garde », la réponse part toute seule, marquée comme automatique.
///
/// Garde-fous : seulement les demandes adressées à ce poste (ni diffusion, ni fichier), jamais une réponse
/// à une réponse automatique (deux sessions de garde se répondraient sans fin), un plafond de coût par
/// expéditeur et par jour, quelques réponses par fil et par heure au plus, et le masquage du diagnostic.
public enum BusAutoReply {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case off, draft, direct
    }

    /// Réglage `bus.autoreply` : session → mode. Une session absente est `off`.
    public static let settingKey = "bus.autoreply"
    /// Réglage `bus.autoreply.daily_usd` : plafond par expéditeur et par jour, au tarif API.
    public static let capKey = "bus.autoreply.daily_usd"
    public static let defaultDailyUSD = 3.0
    public static let capRange = 0.5...50.0
    /// Réponses par fil sur une heure glissante, au-delà on laisse la main à l'utilisateur.
    public static let maxPerThreadPerHour = 4

    /// Première ligne d'une réponse partie seule. Elle dit au destinataire qu'aucun humain ne l'a relue,
    /// et elle sert à reconnaître une réponse automatique pour ne jamais y répondre automatiquement.
    public static let marker = "[réponse automatique"

    public static func header(session: String) -> String {
        "\(marker) de la session « \(session) », rédigée sans outils et non relue]"
    }

    public static func isAutomatic(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(marker)
    }

    /// Statuts d'une ligne de `bus_autoreplies`.
    public enum Status {
        public static let running = "en_cours"
        public static let draft = "brouillon"      // brouillon prêt, pas encore repris
        public static let used = "repris"          // repris dans la zone de réponse
        public static let dismissed = "ecarte"
        public static let sent = "envoye"
        public static let failed = "echec"
        public static let skipped = "ignore"       // garde-fou : rien n'a été demandé à la session
    }

    /// Pourquoi un message reçu ne déclenche pas de réponse, ou nil s'il en déclenche une.
    public static func refusal(kind: String, text: String, recipient: String, me: String) -> String? {
        if recipient != me { return "message diffusé, pas adressé à ce poste" }
        if kind != "demande" { return "message de type \(kind)" }
        if isAutomatic(text) { return "réponse automatique : on n'y répond pas automatiquement" }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "message vide" }
        return nil
    }

    public static func modes(_ db: Database) throws -> [String: Mode] {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [settingKey]),
              let raw = try? JSONDecoder().decode([String: String].self, from: Data(s.utf8)) else { return [:] }
        return raw.compactMapValues(Mode.init(rawValue:))
    }

    public static func mode(_ db: Database, session: String) throws -> Mode {
        try modes(db)[session] ?? .off
    }

    /// Écrit le mode d'une session (`off` la retire du réglage).
    public static func setMode(_ db: Database, session: String, _ mode: Mode) throws {
        var all = try modes(db).mapValues(\.rawValue)
        all[session] = mode == .off ? nil : mode.rawValue
        let data = try JSONEncoder().encode(all)
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [settingKey, String(decoding: data, as: UTF8.self)])
    }

    public static func dailyCap(_ db: Database) throws -> Double {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [capKey]),
              let v = Double(s) else { return defaultDailyUSD }
        return min(max(v, capRange.lowerBound), capRange.upperBound)
    }

    /// Minuit local du jour de `now`, en millisecondes.
    public static func dayStart(_ now: Int64, calendar: Calendar = .current) -> Int64 {
        let d = Date(timeIntervalSince1970: Double(now) / 1000)
        return Int64(calendar.startOfDay(for: d).timeIntervalSince1970 * 1000)
    }

    /// Dépensé aujourd'hui pour cet expéditeur (nom seul : `victor`, quel que soit le dépôt).
    public static func spentToday(_ db: Database, sender: String, now: Int64 = nowMs()) throws -> Double {
        try Double.fetchOne(db, sql: "SELECT coalesce(sum(cost_usd), 0) FROM bus_autoreplies WHERE sender=? AND created_at >= ?",
                            arguments: [sender, dayStart(now)]) ?? 0
    }

    /// Réponses (tentées) sur ce fil dans l'heure.
    public static func recentOnThread(_ db: Database, bus: String, thread: String, now: Int64 = nowMs()) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT count(*) FROM bus_autoreplies WHERE bus_id=? AND thread=? AND status != ? AND created_at >= ?
            """, arguments: [bus, thread, Status.skipped, now - 3_600_000]) ?? 0
    }

    /// Brouillon en attente sur un fil : le plus récent, s'il n'a été ni repris ni écarté.
    public static func pendingDraft(_ db: Database, bus: String, thread: String) throws -> (id: Int64, text: String, session: String, cost: Double?)? {
        guard let r = try Row.fetchOne(db, sql: """
            SELECT id, draft, session_id, cost_usd, status FROM bus_autoreplies
            WHERE bus_id=? AND thread=? AND status IN (?, ?, ?, ?) ORDER BY created_at DESC LIMIT 1
            """, arguments: [bus, thread, Status.draft, Status.used, Status.dismissed, Status.sent]),
              (r["status"] as String?) == Status.draft, let text = r["draft"] as String? else { return nil }
        return (r["id"], text, r["session_id"], r["cost_usd"])
    }
}
