import AgtBus
import AgtCore
import Foundation
import GRDB

/// Daemon `team.*` methods: the team's "observe" step.
extension Services {
    nonisolated(unsafe) static var team: TeamService!

    static func startTeam(_ d: Daemon, bus: BusService) {
        let svc = TeamService(db: d.db, natsPath: bus.natsPath,
                              bucket: d.setting("team.bucket", as: String.self).flatMap { $0.isEmpty ? nil : $0 } ?? TeamService.defaultBucket)
        team = svc
        svc.resolveBus = { s in teamBus(bus, settings: s) }
        svc.spaceChannel = { spaceBuses?.channel(for: $0) }
        svc.peerStore = { peerCards?.cardStore($0) }
        svc.onChange = { d.server.notifyChanged($0) }
        svc.start()
        registerTeamMethods(d, svc, bus)
    }

    /// Bucket bus: the one from the `team.bus` setting if it is active, otherwise the first space team, otherwise the
    /// first active team bus. A setting left on an old, turned-off bus (move to the space) therefore no longer leaves
    /// the feature without a bus. The local bus is only used when explicitly chosen (tests on a single Mac).
    static func teamBus(_ bus: BusService, settings s: TeamSettings) -> BusConfig? {
        TeamService.pickBus(bus.activeConfigs(), chosen: s.bus)
    }

    static func teamSettingsJSON(_ s: TeamSettings) -> JSONValue {
        ["enabled": .bool(s.enabled), "name": .string(s.name), "repos": .array(s.repos.map { .string($0) }),
         "bus": s.bus.map { .string($0) } ?? .null, "discreet": .array(s.discreet.map { .string($0) })]
    }

    static func registerTeamMethods(_ d: Daemon, _ svc: TeamService, _ bus: BusService) {
        let s = d.server
        s.register("team.status") { _ in
            let st = svc.currentStatus()
            let settings = try d.db.read { try TeamSettings.load($0) }
            var o = try JSONValue.from(st).objectValue ?? [:]
            o["settings"] = teamSettingsJSON(settings)
            o["buses"] = .array(bus.activeConfigs().map { .string($0.name) })
            o["bus_labels"] = .object(Dictionary(bus.activeConfigs().map { ($0.name, JSONValue.string($0.label)) }, uniquingKeysWith: { a, _ in a }))
            return .object(o)
        }
        s.register("team.repos.known") { _ in ["repos": .array(try svc.knownRepos().map { .string($0) })] }
        s.register("team.set") { p in
            if let on = p?["enabled"]?.boolValue { try setSetting(d, TeamSettings.enabledKey, .bool(on)) }
            if let name = p?["name"]?.stringValue { try setSetting(d, TeamSettings.nameKey, .string(oneLine(name, max: 60))) }
            if let busName = p?["bus"] {
                try setSetting(d, TeamSettings.busKey, busName.stringValue.flatMap { $0.isEmpty ? nil : JSONValue.string($0) } ?? .null)
            }
            // This Mac's additions to the space rules: repository URL or namespace (`TeamRules`).
            if let repos = p?["repos"]?.arrayValue {
                let out = try TeamRules.validate(repos.compactMap(\.stringValue))
                try setSetting(d, TeamSettings.reposKey, .array(out.map { .string($0) }))
            }
            svc.refresh()
            return teamSettingsJSON(try d.db.read { try TeamSettings.load($0) })
        }
        s.register("team.discreet") { p in
            guard let sid = p?["session"]?.stringValue, let on = p?["discreet"]?.boolValue else { throw AgtError.invalid(L("session and discreet expected")) }
            let id = try d.resolveSession(sid)
            var list = try d.db.read { try TeamSettings.load($0) }.discreet
            list.removeAll { $0 == id }
            if on { list.append(id) }
            // Deleted sessions drop out of the list along the way.
            let alive = try d.db.read { db in
                try Set(String.fetchAll(db, sql: "SELECT id FROM sessions WHERE deleted_at IS NULL"))
            }
            list = list.filter(alive.contains)
            try setSetting(d, TeamSettings.discreetKey, .array(list.map { .string($0) }))
            svc.refresh()
            return ["session": .string(id), "discreet": .bool(on)]
        }
        s.register("team.preview") { p in
            guard let sid = p?["session"]?.stringValue else { throw AgtError.invalid(L("session expected")) }
            let r = try svc.preview(session: try d.resolveSession(sid))
            return ["card": try r.card.map { try JSONValue.from($0) } ?? .null, "reasons": .array(r.reasons.map { .string($0) }),
                    "published": .bool(r.reasons.isEmpty)]
        }
        s.register("team.verdict") { p in
            guard let id = p?["id"]?.intValue else { throw AgtError.invalid(L("id expected")) }
            let raw = p?["verdict"]?.stringValue ?? ""
            let v: String? = raw.isEmpty ? nil : (TeamMatchStore.verdictInput[raw] ?? raw)
            try d.db.write { try TeamMatchStore.setVerdict($0, id: id, verdict: v, now: nowMs()) }
            d.server.notifyChanged(["team_matches"])
            return ["ok": true]
        }
        s.register("team.bucket.create") { _ in
            let c = try svc.createBucket()
            svc.refresh()
            return ["ok": true, "bus": .string(c.name), "bucket": .string(svc.bucket)]
        }
        s.register("team.sync") { _ in
            svc.refresh()
            return ["ok": true]
        }

        // Team space: description in the bucket (`_espace`), members, access check.
        s.register("team.space") { _ in
            let v = try svc.spaceView()
            // Description expired and local copy present: the pass recreates it right away.
            if v.state == "sans_espace" && v.me.enabled { svc.refresh() }
            return try JSONValue.from(v)
        }
        s.register("team.space.create") { p in
            guard let name = p?["name"]?.stringValue, let repos = p?["repos"]?.stringArray else {
                throw AgtError.invalid(L("name and repos expected"))
            }
            let r = try svc.createSpace(name: name, repos: repos)
            svc.refresh()
            d.server.notifyChanged(["settings"])
            return ["ok": true, "bus": .string(r.bus.name), "bucket": .string(svc.bucket), "revision": .int(Int64(r.entry.revision))]
        }
        s.register("team.space.update") { p in
            let edition = p?["edition"]?.intValue.map { Int($0) }
            let r = try svc.updateSpace(name: p?["name"]?.stringValue, repos: p?["repos"]?.stringArray, edition: edition)
            svc.refresh()
            d.server.notifyChanged(["settings"])
            return ["ok": true, "bus": .string(r.bus.name), "revision": .int(Int64(r.entry.revision))]
        }
        // On a plaintext bus, rules someone else adds to the space wait for this approval to be followed here.
        s.register("team.space.accept") { _ in
            let rules = try svc.acceptSpaceRules()
            svc.refresh()
            d.server.notifyChanged(["settings"])
            return ["ok": true, "rules": .array(rules.map { .string($0) })]
        }
        s.register("team.space.check") { _ in
            let r = try svc.checkAccess()
            var o = try JSONValue.from(r.check).objectValue ?? [:]
            o["bus"] = .string(r.bus.name)
            o["bucket"] = .string(svc.bucket)
            o["ok"] = .bool(r.check.ok)
            return .object(o)
        }
    }
}
