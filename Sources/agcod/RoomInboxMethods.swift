import AgtCore
import AgtLive
import AgtTools
import Foundation
import GRDB

/// Messages de salle remis au tour suivant (`RoomInbox`) : dépôt (`agco salle poster`), lecture, accusé de
/// réception du hook UserPromptSubmit.
extension Services {
    static func registerRoomInboxMethods(_ d: Daemon) {
        let s = d.server
        s.register("rooms.inbox.ack") { p in
            let ids = (p?["ids"]?.arrayValue ?? []).compactMap(\.intValue)
            try d.db.write { try RoomInbox.markDelivered($0, ids: ids) }
            if !ids.isEmpty { d.server.notifyChanged(["room_inbox"]) }
            return ["ok": true, "delivered": .int(Int64(ids.count))]
        }
        s.register("rooms.inbox.post") { p in
            guard let roomID = p?["room"]?.stringValue, let raw = p?["session"]?.stringValue,
                  let text = p?["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                throw AgtError.invalid("room, session et text attendus")
            }
            let sid = try d.resolveSession(raw)
            guard let room = try d.db.read({ try Rooms.find($0, id: roomID) }) else { throw AgtError.notFound("salle \(roomID) inconnue") }
            guard room.stoppedAt == nil else { throw AgtError.refused("salle « \(room.subject) » fermée") }
            guard room.participants.contains(where: { $0.sessionID == sid }) else {
                throw AgtError.invalid("cette session ne participe pas à la salle « \(room.subject) »")
            }
            // Sans le hook UserPromptSubmit dans le profil de la session, le message ne serait jamais remis : la
            // salle passe alors par la messagerie de Claude Code (SendMessage), comme avant.
            let dir = try Services.live?.live(sessionID: sid)?.configDir ?? d.db.read { db in
                try String.fetchOne(db, sql: """
                    SELECT p.config_dir FROM session_copies c JOIN profiles p ON p.id=c.profile_id
                    WHERE c.session_id=? AND c.is_subagent=0 ORDER BY c.id DESC LIMIT 1
                    """, arguments: [sid])
            } ?? room.configDir
            guard !HookInstaller.missing(configDir: dir).contains("UserPromptSubmit") else {
                throw AgtError.refused("hook UserPromptSubmit absent de \(dir) : écris-lui par SendMessage (ou agco hook install --profile \(dir))")
            }
            let author = p?["author"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? room.animatorName
            let id = try d.db.write { try RoomInbox.post($0, room: room.id, session: sid, author: author, text: text) }
            d.server.notifyChanged(["room_inbox"])
            return ["ok": true, "id": .int(id), "session": .string(sid)]
        }
        // Écoute d'une session inactive (`agco bus listen`) : ce que le hook UserPromptSubmit lui donnerait au
        // prochain tour, réservations de l'espace comprises, à accuser ensuite par `rooms.inbox.ack`. Une session pas
        // encore indexée est acceptée sous son identifiant complet : ses messages l'attendent déjà dans la file.
        // Veille (`agco hook rewake`, `wake`) : sans réservation (un premier message attend un tour de l'utilisateur,
        // comme dans l'ancien bus), seulement ce qui est déjà à la session (fil tenu, salle), jamais pour des
        // messages `[info]` seuls, et précédé du garde-fou du réveil automatique.
        s.register("rooms.inbox.take") { p in
            guard let raw = p?["session"]?.stringValue, !raw.isEmpty else { throw AgtError.invalid("session attendue") }
            let sid: String
            if let id = try? d.resolveSession(raw) { sid = id }
            else if raw.range(of: "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", options: .regularExpression) != nil { sid = raw }
            else { throw AgtError.notFound("session \(raw) inconnue") }
            let wake = p?["wake"]?.boolValue == true
            if !wake { claimEspaceMessages(d, session: sid, cwd: p?["cwd"]?.stringValue) }
            let pending = try d.db.read { try RoomInbox.pending($0, session: sid) }
            guard let ctx = wake ? RoomInbox.wakeContext(pending) : RoomInbox.context(pending) else {
                return ["session": .string(sid)]
            }
            return ["session": .string(sid), "output": .string(ctx.text), "ids": .array(ctx.ids.map { .int($0) })]
        }
        s.register("rooms.inbox") { p in
            guard let raw = p?["session"]?.stringValue else { throw AgtError.invalid("session attendue") }
            let sid = try d.resolveSession(raw)
            return try JSONValue.from(try d.db.read { try RoomInbox.pending($0, session: sid) })
        }

    }
}
