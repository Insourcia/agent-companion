import AgtCore
import AgtLive
import Foundation
import GRDB

extension Lifecycle {
    public struct RoomOpening: Sendable {
        public var room: Room
        public var command: String
        public var outcome: ScriptOutcome
    }

    /// Prépare une salle sans rien lancer : participantes vivantes, même profil, consigne proposée.
    /// `colleagues` : sessions de collègues de l'espace, invitées (`RoomRemote`) ; il faut au moins une session de ce Mac.
    /// `cwd` : dossier où s'ouvre l'animatrice, dont elle charge les consignes (CLAUDE.md, skills, réglages). Sans
    /// choix, celui de la première participante dont le dossier existe encore.
    public func draftRoom(_ ids: [String], colleagues: [RoomRemote.Colleague] = [], subject: String, maxRounds: Int,
                          maxUSD: Double? = Rooms.defaultBudget, cwd chosen: String? = nil) throws -> (room: Room, prompt: String) {
        if let b = maxUSD, !Rooms.budgetRange.contains(b) {
            throw AgtError.invalid("budget : entre \(Rooms.budgetRange.lowerBound) et \(Rooms.budgetRange.upperBound) $")
        }
        let subject = subject.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !subject.isEmpty else { throw AgtError.invalid("sujet vide") }
        guard Rooms.validRounds(maxRounds) else {
            throw AgtError.invalid("tours : entre \(Rooms.roundsRange.lowerBound) et \(Rooms.roundsRange.upperBound), ou 0 pour ne pas limiter")
        }
        let ids = ids.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let colleagues = colleagues.reduce(into: [RoomRemote.Colleague]()) { if !$0.contains($1) { $0.append($1) } }
        guard !ids.isEmpty else { throw AgtError.invalid("une salle réunit au moins une de tes sessions") }
        guard ids.count + colleagues.count >= 2 else { throw AgtError.invalid("une salle réunit au moins deux sessions") }
        guard ids.count + colleagues.count <= Rooms.maxParticipants else { throw AgtError.invalid("\(Rooms.maxParticipants) sessions au plus par salle") }
        _ = live.refreshNow()
        var parts: [Room.Participant] = []
        var liveDirs = Set<String>()
        var askDirs: [String] = []
        for id in ids {
            // Ouverte avec messagerie : SendMessage. Sinon (endormie, arrêtée, Claude Code trop ancien) :
            // l'animatrice l'interroge par `agco demander`, sans la réveiller.
            let t = try? target(id)
            let mode = t?.transcript.flatMap { Rooms.permissionMode(transcript: $0) }
            // Une session ouverte dans un autre mode que les premières garderait les messages de l'animatrice en
            // attente de son utilisateur : elle répond par `agco demander` à la place.
            let firstMode = Rooms.animatorMode(parts)
            if let l = live.live(sessionID: id), let socket = l.entry.messagingSocketPath,
               firstMode == nil || mode == nil || mode == firstMode {
                liveDirs.insert(l.configDir)
                let name = l.entry.name ?? t?.title ?? String(id.prefix(8))
                parts.append(.init(sessionID: id, name: name, address: "uds:\(socket)", cwd: l.entry.cwd, permissionMode: mode))
            } else {
                guard let t else { throw AgtError.notFound("session \(id.prefix(8)) inconnue") }
                askDirs.append(t.configDir)
                parts.append(.init(sessionID: id, name: t.title, address: Room.Participant.askAddress(id), cwd: t.cwd, permissionMode: mode))
            }
        }
        parts += colleagues.map { Room.Participant.remote(bus: $0.bus, handle: $0.handle) }
        guard liveDirs.count <= 1, let dir = liveDirs.first ?? askDirs.first else {
            throw AgtError.refused("sessions ouvertes de profils différents : la messagerie de Claude Code ne relie que les sessions d'un même compte")
        }
        let cwd = try Rooms.animatorDirectory(chosen: chosen, participants: parts)
        let room = Room(id: UUID().uuidString.lowercased(), subject: subject, animatorSessionID: UUID().uuidString.lowercased(),
                        configDir: dir, cwd: cwd, participants: parts, maxRounds: maxRounds,
                        createdAt: Int64(Date().timeIntervalSince1970), maxUSD: maxUSD)
        return (room, Rooms.prompt(subject: subject, participants: parts, maxRounds: maxRounds, maxUSD: maxUSD))
    }

    /// Arrête une salle : endort l'animatrice (l'onglet se reprend, le fil reste) et note l'arrêt. `reason` :
    /// « manuel » (bouton Arrêter) ou « budget » (garde du démon).
    @discardableResult
    public func stopRoom(_ id: String, reason: String, note: String? = nil) throws -> SleepResult {
        guard let room = try db.read({ try Rooms.find($0, id: id) }) else { throw AgtError.notFound("salle \(id) inconnue") }
        let r = sleep([room.animatorSessionID], note: note ?? "salle « \(room.subject) » arrêtée", force: true)
        for h in r.handoffs { _ = try? iterm.run(h) }
        try db.write { db in
            try db.execute(sql: "UPDATE rooms SET stopped_at=coalesce(stopped_at, ?), stop_reason=coalesce(stop_reason, ?) WHERE id=?",
                           arguments: [Int64(Date().timeIntervalSince1970), reason, room.id])
        }
        onChange(["rooms"])
        return r
    }

    /// Ouvre la salle : enregistre-la, puis lance l'animatrice dans un nouvel onglet avec la consigne relue.
    public func openRoom(_ ids: [String], colleagues: [RoomRemote.Colleague] = [], subject: String, maxRounds: Int,
                         maxUSD: Double? = Rooms.defaultBudget, cwd: String? = nil, prompt: String?, ask: Bool = false,
                         localOK: Bool = false) throws -> RoomOpening {
        let d = try draftRoom(ids, colleagues: colleagues, subject: subject, maxRounds: maxRounds, maxUSD: maxUSD, cwd: cwd)
        let text = prompt.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? d.prompt
        let cmd = Rooms.launchCommand(d.room, promptFile: try Rooms.writePrompt(text, roomID: d.room.id))
        try db.write { try Rooms.save($0, d.room) }
        let o = try newTab(command: cmd, ask: ask, localOK: localOK)
        onChange(["rooms"])
        return RoomOpening(room: d.room, command: cmd, outcome: o)
    }
}
