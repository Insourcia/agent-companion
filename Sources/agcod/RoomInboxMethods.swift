import AgtCore
import AgtLive
import AgtTools
import Foundation
import GRDB

/// Room messages delivered on the next turn (`RoomInbox`): posting (`agco room post`), reading, acknowledgement
/// from the UserPromptSubmit hook.
extension Services {
    static func registerRoomInboxMethods(_ d: Daemon) {
        let s = d.server
        s.register("rooms.inbox.ack") { p in
            let ids = (p?["ids"]?.arrayValue ?? []).compactMap(\.intValue)
            let now = nowMs()
            try d.db.write { try RoomInbox.markDelivered($0, ids: ids, now: now) }
            if !ids.isEmpty { d.server.notifyChanged(["room_inbox"]) }
            // A bus message a session took no longer calls for the user: the menu bar bubble drops it.
            bus?.refreshAwaiting(inboxIDs: ids)
            // Handed by the watch to a session it wakes: that session may not reply itself, the user owes the reply
            // (the session waits for them at the end of its turn, `HookState.owedFrom`).
            if p?["wake"]?.boolValue == true || p?["wake_check"] != nil,
               let owed = try? d.db.write({ try HookState.oweReplies($0, inboxIDs: ids, now: now) }), !owed.isEmpty {
                d.server.notifyChanged(["session_hooks"])
            }
            // Acknowledged by the watch: check in the transcript that Claude Code turned the messages into a turn.
            if let w = p?["wake_check"], let sid = w["session"]?.stringValue, let path = w["transcript"]?.stringValue,
               let marker = w["marker"]?.stringValue, !marker.isEmpty, !ids.isEmpty,
               let offset = w["offset"]?.intValue, offset >= 0 {
                checkWakeDelivery(d, WakeCheck(session: sid, ids: ids, deliveredAt: now, transcript: path,
                                               offset: UInt64(offset), marker: marker))
            }
            return ["ok": true, "delivered": .int(Int64(ids.count))]
        }
        s.register("rooms.inbox.post") { p in
            guard let roomID = p?["room"]?.stringValue, let raw = p?["session"]?.stringValue,
                  let text = p?["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                throw AgtError.invalid(L("room, session and text expected"))
            }
            let sid = try d.resolveSession(raw)
            guard let room = try d.db.read({ try Rooms.find($0, id: roomID) }) else { throw AgtError.notFound(L(format: "unknown room %@", roomID)) }
            guard room.stoppedAt == nil else { throw AgtError.refused(L(format: "room “%@” closed", room.subject)) }
            guard room.participants.contains(where: { $0.sessionID == sid }) else {
                throw AgtError.invalid(L(format: "this session is not taking part in room “%@”", room.subject))
            }
            // Without the UserPromptSubmit hook in the session's profile, the message would never be delivered: the
            // room then goes through Claude Code messaging (SendMessage), as before.
            let dir = try Services.live?.live(sessionID: sid)?.configDir ?? d.db.read { db in
                try String.fetchOne(db, sql: """
                    SELECT p.config_dir FROM session_copies c JOIN profiles p ON p.id=c.profile_id
                    WHERE c.session_id=? AND c.is_subagent=0 ORDER BY c.id DESC LIMIT 1
                    """, arguments: [sid])
            } ?? room.configDir
            guard !HookInstaller.missing(configDir: dir).contains("UserPromptSubmit") else {
                throw AgtError.refused(L(format: "UserPromptSubmit hook missing from %@: write to it with SendMessage (or agco hook install --profile %@)", dir, dir))
            }
            let author = p?["author"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? room.animatorName
            let id = try d.db.write { try RoomInbox.post($0, room: room.id, session: sid, author: author, text: text) }
            d.server.notifyChanged(["room_inbox"])
            return ["ok": true, "id": .int(id), "session": .string(sid)]
        }
        // Listening by an idle session (`agco bus listen`): what the UserPromptSubmit hook would give it on the next
        // turn, space claims included, to be acknowledged afterwards through `rooms.inbox.ack`. A session not yet
        // indexed is accepted under its full identifier: its messages are already waiting for it in the queue.
        // Watch (`agco hook rewake`, `wake`): the idle session is recorded as watching, then claims like a turn
        // does. A first message wakes the session elected among those that can take it (`BusElection`), as the old
        // bus's watcher did, instead of waiting for a human prompt. Never for `[info]` messages alone, and preceded
        // by the auto-wake safeguard.
        s.register("rooms.inbox.take") { p in
            guard let raw = p?["session"]?.stringValue, !raw.isEmpty else { throw AgtError.invalid(L("session expected")) }
            let sid: String
            if let id = try? d.resolveSession(raw) { sid = id }
            else if raw.range(of: "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", options: .regularExpression) != nil { sid = raw }
            else { throw AgtError.notFound(L(format: "unknown session %@", raw)) }
            let wake = p?["wake"]?.boolValue == true
            if wake { busWatchers.polled(sid, cwd: p?["cwd"]?.stringValue) }
            if !wake || takesNewThreads(d, sid) { claimSpaceMessages(d, session: sid, cwd: p?["cwd"]?.stringValue) }
            let running = Services.live?.live(sessionID: sid)
            let resting = running.map(atRest) ?? true
            var pending = try d.db.read { try RoomInbox.pending($0, session: sid) }
            if wake && resting { pending = withOpenItems(d, session: sid, pending) }
            guard let ctx = wake ? RoomInbox.wakeContext(pending, working: running?.entry.status == "busy", atRest: resting)
                                 : RoomInbox.context(pending) else {
                return ["session": .string(sid)]
            }
            return ["session": .string(sid), "output": .string(ctx.text), "ids": .array(ctx.ids.map { .int($0) })]
        }
        s.register("rooms.inbox") { p in
            guard let raw = p?["session"]?.stringValue else { throw AgtError.invalid(L("session expected")) }
            let sid = try d.resolveSession(raw)
            return try JSONValue.from(try d.db.read { try RoomInbox.pending($0, session: sid) })
        }

    }
}
