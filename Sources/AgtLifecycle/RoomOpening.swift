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

    /// Prepares a room without starting anything: live participants, same profile, suggested instructions.
    /// `colleagues`: sessions of colleagues in the space, invited (`RoomRemote`); at least one session from this Mac is required.
    /// `cwd`: folder where the host opens, from which it loads its instructions (CLAUDE.md, skills, settings). With no
    /// choice, that of the first participant whose folder still exists.
    public func draftRoom(_ ids: [String], colleagues: [RoomRemote.Colleague] = [], subject: String, maxRounds: Int,
                          maxUSD: Double? = Rooms.defaultBudget, cwd chosen: String? = nil,
                          hostProfile: String? = nil) throws -> (room: Room, prompt: String, profiles: [String]) {
        if let b = maxUSD, !Rooms.budgetRange.contains(b) {
            throw AgtError.invalid(L(format: "budget: between $%@ and $%@", "\(Rooms.budgetRange.lowerBound)", "\(Rooms.budgetRange.upperBound)"))
        }
        let subject = subject.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !subject.isEmpty else { throw AgtError.invalid(L("empty subject")) }
        guard Rooms.validRounds(maxRounds) else {
            throw AgtError.invalid(L(format: "rounds: between %@ and %@, or 0 for no limit", "\(Rooms.roundsRange.lowerBound)", "\(Rooms.roundsRange.upperBound)"))
        }
        let ids = ids.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let colleagues = colleagues.reduce(into: [RoomRemote.Colleague]()) { if !$0.contains($1) { $0.append($1) } }
        guard !ids.isEmpty else { throw AgtError.invalid(L("a room brings together at least one of your sessions")) }
        guard ids.count + colleagues.count >= 2 else { throw AgtError.invalid(L("a room brings together at least two sessions")) }
        guard ids.count + colleagues.count <= Rooms.maxParticipants else { throw AgtError.invalid(L(format: "%@ sessions at most per room", "\(Rooms.maxParticipants)")) }
        _ = live.refreshNow()
        // Claude Code messaging only links sessions of one account: the host runs under one profile (the one asked for,
        // else the profile with the most open sessions), and the open sessions of other profiles answer through
        // `agco ask`, like sleeping ones.
        var openDirs: [String] = []
        for id in ids { if let l = live.live(sessionID: id), l.entry.messagingSocketPath != nil { openDirs.append(l.configDir) } }
        let profiles = openDirs.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let hostDir = hostProfile.flatMap { profiles.contains($0) ? $0 : nil }
            ?? profiles.max { a, b in openDirs.filter { $0 == a }.count < openDirs.filter { $0 == b }.count }
        var parts: [Room.Participant] = []
        var liveDirs = Set<String>()
        var askDirs: [String] = []
        for id in ids {
            // Open with messaging: SendMessage. Otherwise (asleep, stopped, Claude Code too old):
            // the host queries it through `agco ask`, without waking it.
            let t = try? target(id)
            let mode = t?.transcript.flatMap { Rooms.permissionMode(transcript: $0) }
            // A session open in a different mode from the first ones would hold the host's messages waiting for
            // its user: it answers through `agco ask` instead.
            let firstMode = Rooms.animatorMode(parts)
            if let l = live.live(sessionID: id), let socket = l.entry.messagingSocketPath,
               firstMode == nil || mode == nil || mode == firstMode, l.configDir == hostDir {
                liveDirs.insert(l.configDir)
                let name = l.entry.name ?? t?.title ?? String(id.prefix(8))
                parts.append(.init(sessionID: id, name: name, address: "uds:\(socket)", cwd: l.entry.cwd, permissionMode: mode))
            } else {
                guard let t else { throw AgtError.notFound(L(format: "unknown session %@", String(id.prefix(8)))) }
                askDirs.append(t.configDir)
                parts.append(.init(sessionID: id, name: t.title, address: Room.Participant.askAddress(id), cwd: t.cwd, permissionMode: mode))
            }
        }
        parts += colleagues.map { Room.Participant.remote(bus: $0.bus, handle: $0.handle) }
        guard let dir = hostDir ?? liveDirs.first ?? askDirs.first else { throw AgtError.invalid(L("a room brings together at least one of your sessions")) }
        let cwd = try Rooms.animatorDirectory(chosen: chosen, participants: parts)
        let room = Room(id: UUID().uuidString.lowercased(), subject: subject, animatorSessionID: UUID().uuidString.lowercased(),
                        configDir: dir, cwd: cwd, participants: parts, maxRounds: maxRounds,
                        createdAt: Int64(Date().timeIntervalSince1970), maxUSD: maxUSD)
        return (room, Rooms.prompt(subject: subject, participants: parts, maxRounds: maxRounds, maxUSD: maxUSD), profiles)
    }

    /// Stops a room: puts the host to sleep (the tab can be resumed, the thread stays) and records the stop. `reason`:
    /// "manual" (Stop button) or "budget" (daemon guard).
    @discardableResult
    public func stopRoom(_ id: String, reason: String, note: String? = nil) throws -> SleepResult {
        guard let room = try db.read({ try Rooms.find($0, id: id) }) else { throw AgtError.notFound(L(format: "unknown room %@", id)) }
        let r = sleep([room.animatorSessionID], note: note ?? L(format: "room “%@” stopped", room.subject), force: true)
        for h in r.handoffs { _ = try? iterm.run(h) }
        try db.write { db in
            try db.execute(sql: "UPDATE rooms SET stopped_at=coalesce(stopped_at, ?), stop_reason=coalesce(stop_reason, ?) WHERE id=?",
                           arguments: [Int64(Date().timeIntervalSince1970), reason, room.id])
        }
        onChange(["rooms"])
        return r
    }

    /// Opens the room: records it, then starts the host in a new tab with the reviewed instructions.
    public func openRoom(_ ids: [String], colleagues: [RoomRemote.Colleague] = [], subject: String, maxRounds: Int,
                         maxUSD: Double? = Rooms.defaultBudget, cwd: String? = nil, hostProfile: String? = nil, prompt: String?, ask: Bool = false,
                         localOK: Bool = false) throws -> RoomOpening {
        let d = try draftRoom(ids, colleagues: colleagues, subject: subject, maxRounds: maxRounds, maxUSD: maxUSD, cwd: cwd, hostProfile: hostProfile)
        let text = prompt.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? d.prompt
        let cmd = Rooms.launchCommand(d.room, promptFile: try Rooms.writePrompt(text, roomID: d.room.id))
        try db.write { try Rooms.save($0, d.room) }
        let o = try newTab(command: cmd, ask: ask, localOK: localOK)
        onChange(["rooms"])
        return RoomOpening(room: d.room, command: cmd, outcome: o)
    }
}
