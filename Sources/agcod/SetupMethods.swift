import AgtCore
import AgtLifecycle
import Foundation

/// `setup.*`: the account, the model and the effort in use at the moment (`CurrentSetup`).
extension Services {
    static func registerSetupMethods(_ d: Daemon) {
        func answer(_ s: CurrentSetup) throws -> JSONValue {
            let own = try d.db.read { try CurrentSetup.ownSessions($0) }
            let label = try s.account.flatMap { id in try d.db.read { try ProfileRow.fetchAll($0) }.first { $0.id == id }?.displayLabel }
            return ["account": s.account.map { .int($0) } ?? .null, "account_label": label.map { .string($0) } ?? .null,
                    "model": s.model.map { .string($0) } ?? .null, "effort": s.effort.map { .string($0) } ?? .null,
                    "resumes": .bool(s.resumes), "own_sessions": .array(own.map { .string($0) })]
        }
        d.server.register("setup.get") { _ in try answer(try d.db.read { try CurrentSetup.load($0) }) }

        /// Only the fields given change; `null` goes back to automatic. The first choice also covers resumed sessions,
        /// unless `resumes` says otherwise.
        d.server.register("setup.set") { p in
            guard case .object(let o)? = p else { throw AgtError.invalid(L("account, model, effort or resumes expected")) }
            var account: Int64?
            if let v = o["account"], v != .null {
                guard let id = v.intValue, try d.db.read({ try ProfileRow.fetchAll($0) }).contains(where: { $0.id == id && $0.enabled && $0.agent == "claude-code" })
                else { throw AgtError.invalid(L("the account must be a followed Claude Code profile")) }
                account = id
            }
            if let m = o["model"]?.stringValue, !Transfer.isModelArgument(m) { throw AgtError.invalid(L(format: "invalid model: %@", m)) }
            if let e = o["effort"]?.stringValue, EffortLevel.rank(e) < 0 {
                throw AgtError.invalid(L(format: "effort expected: %@", EffortLevel.order.joined(separator: ", ")))
            }
            let s = try d.db.write { db -> CurrentSetup in
                var s = try CurrentSetup.load(db)
                if try !CurrentSetup.isChosen(db) { s.resumes = true }
                if o["account"] != nil { s.account = account }
                if let m = o["model"] { s.model = m.stringValue }
                if let e = o["effort"] { s.effort = e.stringValue }
                if let r = o["resumes"]?.boolValue { s.resumes = r }
                try s.save(db)
                return s
            }
            AgtLog.shared.info("setup: account \(s.account.map { "\($0)" } ?? "auto"), model \(s.model ?? "-"), effort \(s.effort ?? "-"), resumed sessions \(s.resumes)")
            d.server.notifyChanged(["settings"])
            return try answer(s)
        }

        /// A session that keeps its own account, model and effort when it resumes.
        d.server.register("setup.own") { p in
            guard let raw = p?["id"]?.stringValue else { throw AgtError.invalid(L("session expected")) }
            let id = try d.resolveSession(raw)
            let on = p?["on"]?.boolValue ?? true
            try d.db.write { try CurrentSetup.setOwn($0, session: id, on: on) }
            d.server.notifyChanged(["settings", "sessions"])
            return ["session": .string(id), "own": .bool(on)]
        }
    }
}
