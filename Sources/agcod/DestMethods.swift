import AgtCore
import AgtDest
import AgtLLM
import AgtLifecycle
import Foundation

/// Daemon `export.*` and `dest.*` methods (spec §10, milestone 7).
extension Services {
    nonisolated(unsafe) static var dest: DestinationService!

    static func startDest(_ d: Daemon) {
        let svc = DestinationService(db: d.db)
        dest = svc
        svc.onChange = { d.server.notifyChanged($0) }
        // Written by the LLM engine (`export` type, `journal` routing by default).
        svc.drafter = { id, destination in
            guard let engine = llm else { throw DestFailure(L("LLM engine unavailable")) }
            let o = try engine.run(LLMJob(type: .export, sessions: [id], trigger: "export", params: ["destination": .string(destination.rawValue)]))
            guard o.ok, let out = o.output else { throw DestFailure(L(format: "drafting failed: %@", o.failure ?? L("engine failure"))) }
            return Draft(title: out["titre"]?.stringValue ?? "", body: out["corps"]?.stringValue ?? "", tags: out["etiquettes"]?.stringArray ?? [])
        }
        // Notion mirror of the journals: after each successful journal, outside the engine queue.
        llm?.onSuccess = { job in
            guard job.type == .journal, let id = job.sessions.first else { return }
            DispatchQueue.global(qos: .utility).async {
                do {
                    let r = try svc.syncJournal(session: id)
                    if r == "mis à jour" { AgtLog.shared.info("Notion : journal de \(id.prefix(8)) recopié") }
                } catch { AgtLog.shared.info("Notion : journal de \(id.prefix(8)) non recopié : \(error)") }
            }
        }
        // Notion mirror of the iTerm layout, after each capture (every 60 s).
        snapshots?.onCaptured = { layout in
            let panes = layout.panes.compactMap { p -> DestinationService.PanePosition? in
                guard let c = p.claude else { return nil }
                return .init(session: c.session_id, window: p.window_slot ?? p.window_order, tab: p.tab, pane: p.pane, status: c.status)
            }
            DispatchQueue.global(qos: .utility).async { svc.syncLayout(panes) }
        }
        registerDestMethods(d, svc)
    }

    static func destination(_ p: JSONValue?) throws -> Destination {
        guard let s = p?["destination"]?.stringValue, let dd = Destination(rawValue: s) else {
            throw AgtError.invalid(L(format: "destination expected: %@", Destination.allCases.map(\.rawValue).joined(separator: ", ")))
        }
        return dd
    }

    @discardableResult
    static func destWrap<T>(_ f: () throws -> T) throws -> T {
        do { return try f() } catch let e as DestFailure { throw AgtError.refused(e.message) }
    }

    static func registerDestMethods(_ d: Daemon, _ svc: DestinationService) {
        let s = d.server
        s.register("dest.get") { _ in svc.config() }
        s.register("dest.set") { p in
            let dd = try destination(p)
            if let on = p?["enabled"]?.boolValue { try svc.setSetting("dest.\(dd.rawValue).enabled", .bool(on)) }
            if dd == .notion, let on = p?["journal_sync"]?.boolValue { try svc.setSetting("dest.notion.journal_sync", .bool(on)) }
            if dd == .notion, let on = p?["layout_sync"]?.boolValue { try svc.setSetting("dest.notion.layout_sync", .bool(on)) }
            for f in DestinationService.fields(dd) {
                if let v = p?[f.key] { try svc.setSetting("dest.\(dd.rawValue).\(f.key)", v) }
            }
            return svc.config()
        }
        s.register("dest.key") { p in
            let dd = try destination(p)
            guard dd.needsToken else { throw AgtError.invalid(L(format: "%@ has no token", dd.label)) }
            let key = p?["key"]?.stringValue ?? ""
            try destWrap {
                do { key.isEmpty ? try svc.keys.deleteKey(for: dd.rawValue) : try svc.keys.setKey(key, for: dd.rawValue) }
                catch let f as LLMFailure { throw DestFailure(f.message) }
            }
            AgtLog.shared.info("jeton \(dd.rawValue) \(key.isEmpty ? "retiré du" : "rangé dans le") trousseau")
            d.server.notifyChanged(["settings"])
            return ["destination": .string(dd.rawValue), "token": .bool(svc.keys.hasKey(for: dd.rawValue))]
        }
        s.register("dest.test") { p in
            let dd = try destination(p)
            return ["destination": .string(dd.rawValue), "ok": true, "detail": .string(try destWrap { try svc.test(dd) })]
        }
        s.register("dest.import_notion") { p in
            let path = p?["path"]?.stringValue ?? "~/.claude/hooks/notion-session-logger/logger.env"
            let detail = try destWrap { try svc.importNotion(from: path) }
            AgtLog.shared.info("Notion : \(detail)")
            return ["detail": .string(detail), "config": svc.config()]
        }
        s.register("dest.notion.journal_sync") { p in
            let id = try d.resolveSession(try ids(p)[0])
            return ["session": .string(id), "result": .string(try destWrap { try svc.syncJournal(session: id) })]
        }
        s.register("export.status") { p in
            let id = try d.resolveSession(try ids(p)[0])
            return try destWrap { try svc.status(session: id) }
        }
        s.register("export.draft") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let dd = try destination(p)
            let draft = try destWrap { try svc.draft(session: id, dd) }
            return ["session": .string(id), "destination": .string(dd.rawValue), "title": .string(draft.title),
                    "body": .string(draft.body), "tags": .array(draft.tags.map(JSONValue.string))]
        }
        s.register("export.run") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let dd = try destination(p)
            var given: Draft?
            if let t = p?["title"]?.stringValue, let b = p?["body"]?.stringValue {
                given = Draft(title: t, body: b, tags: p?["tags"]?.stringArray ?? [])
            }
            return try destWrap { try svc.send(session: id, dd, draft: given, folder: p?["folder"]?.stringValue, fresh: p?["new"]?.boolValue ?? false) }
        }
    }
}
