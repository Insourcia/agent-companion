import AgtBus
import AgtCore
import AgtLifecycle
import Foundation
import GRDB

/// Daemon `send.*` methods (ticket "App: send and resume a session"): prepare sending a session (secrets redacted,
/// git state), send it after review, then on the teammate's side open it, resume it in a profile and their clone of
/// the repository, or receive a dropped file.
extension Services {
    /// Preparations awaiting review, and opened sends awaiting resumption: kept in memory for 30 min.
    final class SendCache: @unchecked Sendable {
        private let lock = NSLock()
        private var preparations: [String: (prep: Transfer.SendPreparation, at: Int64)] = [:]
        private var opened: [String: (r: SpaceSends.Received, at: Int64)] = [:]
        static let lifeMs: Int64 = 30 * 60_000

        func keep(_ p: Transfer.SendPreparation) -> String {
            let token = SendPointer.newID()
            lock.withLock {
                let now = nowMs()
                preparations = preparations.filter { now - $0.value.at < Self.lifeMs }
                preparations[token] = (p, now)
            }
            return token
        }

        func preparation(_ token: String) -> Transfer.SendPreparation? {
            lock.withLock { preparations[token].flatMap { nowMs() - $0.at < Self.lifeMs ? $0.prep : nil } }
        }

        func drop(_ token: String) { lock.withLock { preparations[token] = nil } }

        func keepOpened(_ id: String, _ r: SpaceSends.Received) {
            lock.withLock {
                let now = nowMs()
                opened = opened.filter { now - $0.value.at < Self.lifeMs }
                opened[id] = (r, now)
            }
        }

        func opened(_ id: String) -> SpaceSends.Received? {
            lock.withLock { opened[id].flatMap { nowMs() - $0.at < Self.lifeMs ? $0.r : nil } }
        }

        func dropOpened(_ id: String) { lock.withLock { opened[id] = nil } }
    }

    nonisolated(unsafe) static let sendCache = SendCache()

    /// Sends received on this Mac (`ReceivedSendsFile`). Past 30 days, the send no longer exists in the space anyway.
    static func receivedSends(_ d: Daemon) -> [String: [String: JSONValue]] { ReceivedSendsFile.load(in: d.paths.supportDir) }

    static func recordReceived(_ d: Daemon, _ id: String, _ info: [String: JSONValue]) {
        ReceivedSendsFile.record(id, info, in: d.paths.supportDir)
    }

    static func findingsJSON(_ f: [SecretScan.Finding], cap: Int = 200) -> JSONValue {
        var seen: Set<SecretScan.Finding> = []
        return .array(f.filter { seen.insert($0).inserted }.prefix(cap).map { ["kind": .string($0.kind), "excerpt": .string($0.excerpt)] })
    }

    static func gitJSON(_ g: Git.State?) -> JSONValue {
        guard let g else { return .null }
        var o: [String: JSONValue] = ["root": .string(g.root), "commit": .string(g.commit), "ahead": .int(Int64(g.ahead)),
                                      "pushed": .bool(g.pushed), "modified": .array(g.dirty.map { .string($0) }), "modified_count": .int(Int64(g.dirtyCount))]
        if let r = g.remote { o["remote"] = .string(r) }
        if let b = g.branch { o["branch"] = .string(b) }
        if let u = g.upstream { o["upstream"] = .string(u) }
        if let c = g.containedIn { o["contained_in"] = .string(c) }
        return .object(o)
    }

    /// Reachable space teams, and their members to send to (excluding oneself).
    static func sendTargets(_ svc: BusService) -> JSONValue {
        .array(svc.activeConfigs().filter { $0.space != nil }.compactMap { c in
            guard let ch = svc.spaceChannel(c), let s = try? ch.snapshot() else { return nil }
            let me = s.handle(of: ch.account)
            let members = s.handles.values.filter { $0 != me }.sorted()
            return ["bus": .string(c.name), "name": .string(c.space?.teamName ?? c.label), "members": .array(members.map { .string($0) })]
        })
    }

    /// Folders on this Mac that are clones of the `remote` repository (based on known projects): reads
    /// `.git/config`, without running git for each project.
    static func localClones(_ d: Daemon, remote: String) -> [String] {
        let want = Git.normalizedRemote(remote)
        let cwds = (try? d.db.read { db in try String.fetchAll(db, sql: "SELECT DISTINCT cwd FROM projects WHERE cwd IS NOT NULL") }) ?? []
        var roots: Set<String> = [], out: [String] = []
        for cwd in cwds {
            // Linked worktrees (`.claude/worktrees/…`) are not offered: the main clone is enough.
            guard let (root, urls, linked) = gitConfigRemotes(containing: cwd), !linked, roots.insert(root).inserted else { continue }
            if urls.contains(where: { Git.normalizedRemote($0) == want }) { out.append(root) }
        }
        return out.sorted()
    }

    /// Root of the repository containing `dir`, the URLs of its remotes read from its config, and whether it is a
    /// linked worktree (`git worktree add`).
    static func gitConfigRemotes(containing dir: String) -> (String, [String], Bool)? {
        let fm = FileManager.default
        var cur = dir
        while cur != "/" && !cur.isEmpty {
            let dotgit = (cur as NSString).appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotgit, isDirectory: &isDir) {
                var gitdir = dotgit, linked = false
                if !isDir.boolValue {
                    guard let s = try? String(contentsOfFile: dotgit, encoding: .utf8), let r = s.range(of: "gitdir:") else { return nil }
                    let p = s[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    gitdir = p.hasPrefix("/") ? p : (cur as NSString).appendingPathComponent(p)
                    if let common = try? String(contentsOfFile: (gitdir as NSString).appendingPathComponent("commondir"), encoding: .utf8) {
                        let c = common.trimmingCharacters(in: .whitespacesAndNewlines)
                        linked = true
                        gitdir = c.hasPrefix("/") ? c : ((gitdir as NSString).appendingPathComponent(c) as NSString).standardizingPath
                    }
                }
                guard let conf = try? String(contentsOfFile: (gitdir as NSString).appendingPathComponent("config"), encoding: .utf8) else { return nil }
                var urls: [String] = [], inRemote = false
                for raw in conf.split(separator: "\n") {
                    let line = raw.trimmingCharacters(in: .whitespaces)
                    if line.hasPrefix("[") { inRemote = line.hasPrefix("[remote "); continue }
                    if inRemote, line.hasPrefix("url"), let eq = line.firstIndex(of: "=") {
                        urls.append(line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces))
                    }
                }
                return (cur, urls, linked)
            }
            cur = (cur as NSString).deletingLastPathComponent
        }
        return nil
    }

    static func contentJSON(_ d: Daemon, _ id: String, _ r: SpaceSends.Received) -> JSONValue {
        let c = r.content
        var o: [String: JSONValue] = ["id": .string(id), "type": .string(c.kind.rawValue), "name": .string(c.name), "from": .string(r.author),
                                      "to": .string(c.to), "at": .int(c.at)]
        if let n = c.note { o["note"] = .string(n) }
        if let f = c.file { o["size"] = .int(Int64(f.count)) }
        if let s = c.session {
            var so: [String: JSONValue] = ["id": .string(s.id), "origin_folder": .string(s.cwd), "masked": .int(Int64(s.masked)),
                                           "size": .int(Int64(s.size)), "files": .int(Int64(s.files.count))]
            if let t = s.title { so["title"] = .string(t) }
            if let g = s.git {
                var go: [String: JSONValue] = ["remote": .string(g.remote), "commit": .string(g.commit), "pushed": .bool(g.pushed),
                                               "subfolder": .string(g.relDir)]
                if let b = g.branch { go["branch"] = .string(b) }
                if let h = g.rootFromHome { go["from_home"] = .string(h) }
                so["git"] = .object(go)
                o["folders"] = .array(localClones(d, remote: g.remote).map { .string($0) })
                o["suggestion"] = .string((NSHomeDirectory() as NSString).appendingPathComponent(g.rootFromHome ?? (g.root as NSString).lastPathComponent))
            } else {
                o["folders"] = .array(FileManager.default.fileExists(atPath: s.cwd) ? [.string(s.cwd)] : [])
            }
            let here = (try? d.db.read { db in
                try String.fetchAll(db, sql: """
                    SELECT COALESCE(p.label, p.config_dir) FROM session_copies c JOIN profiles p ON p.id=c.profile_id WHERE c.session_id=? AND c.is_subagent=0
                    """, arguments: [s.id])
            }) ?? []
            so["already_here"] = .array(here.map { .string($0) })
            o["session"] = .object(so)
            o["profiles"] = .array(kitProfiles(d).map { ["folder": .string($0.configDir), "name": .string($0.displayLabel)] })
        }
        if let rec = receivedSends(d)[id] { o["received"] = .object(rec) }
        return .object(o)
    }

    /// Opened send (taken from the cache, otherwise read again from the space).
    static func openedSend(_ svc: BusService, bus: String, id: String) throws -> SpaceSends.Received {
        if let r = sendCache.opened(id) { return r }
        guard let r = try svc.spaceSends(bus: bus).fetch(id) else {
            throw AgtError.notFound(L("send not found: already received, withdrawn, or expired (7 days)"))
        }
        sendCache.keepOpened(id, r)
        return r
    }

    /// A send to a person is deleted from the space as soon as they receive it (not when the sender reviews it).
    static func dropIfReceived(_ svc: BusService, bus: String, id: String, _ r: SpaceSends.Received) {
        sendCache.dropOpened(id)
        guard r.content.to != "all", let sends = try? svc.spaceSends(bus: bus), (try? sends.channel.myHandle()) == r.content.to else { return }
        do { try sends.delete(id) } catch { AgtLog.shared.info("envoi \(id.prefix(8)) : effacement impossible (\(error)) ; il expirera seul") }
    }

    static func registerSendMethods(_ d: Daemon, _ svc: BusService) {
        let s = d.server

        s.register("send.prepare") { p in
            let id = try d.resolveSession(try string(p, "session"))
            let prep = try transfer.prepareSend(id, maskDoubtful: p?["mask_doubtful"]?.boolValue ?? false)
            let token = sendCache.keep(prep)
            return ["preparation": .string(token), "session": .string(id), "title": .string(prep.title), "in_progress": .bool(prep.live),
                    "size": .int(Int64(prep.session.size)), "files": .int(Int64(prep.session.files.count)),
                    "folder": .string(prep.session.cwd), "git": gitJSON(prep.git),
                    "masked": findingsJSON(prep.masked), "masked_count": .int(Int64(prep.masked.count)),
                    "doubtful": findingsJSON(prep.doubtful), "doubtful_count": .int(Int64(prep.doubtful.count)),
                    "teams": sendTargets(svc)]
        }

        // Push the session's branch before sending, on request (the teammate fetches it through git).
        s.register("send.push") { p in
            let id = try d.resolveSession(try string(p, "session"))
            let recorded = try d.db.read { db in try String.fetchOne(db, sql: "SELECT git_branch FROM sessions WHERE id=?", arguments: [id]) }
            guard let cwd = try lifecycle.target(id).cwd, let st = Git.state(of: cwd, branch: recorded) else { throw AgtError.refused(L("folder outside a git repository")) }
            guard let branch = st.branch else { throw AgtError.refused(L("detached HEAD: switch to a branch first")) }
            guard let remote = st.remoteName else { throw AgtError.refused(L("no remote: nowhere to push")) }
            // The session's branch, whether checked out or not; never forced.
            let args = st.upstream.map { ["push", remote, "refs/heads/\(branch):refs/heads/\($0)"] } ?? ["push", "-u", remote, "refs/heads/\(branch):refs/heads/\(branch)"]
            let r = Git.run(args, in: st.root, timeout: 300)
            guard r.status == 0 else { throw AgtError.refused(L(format: "git push failed: %@", String(r.out.suffix(400)))) }
            return ["output": .string(String(r.out.suffix(1000))), "git": gitJSON(Git.state(of: cwd, branch: recorded))]
        }

        s.register("send.send") { p in
            let token = try string(p, "preparation"), bus = try string(p, "bus"), to = try string(p, "to")
            guard to != "all" else { throw AgtError.invalid(L("a session is sent to one person")) }
            guard let prep = sendCache.preparation(token) else { throw AgtError.refused(L("preparation expired: run the review again")) }
            let note = p?["note"]?.stringValue.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            let content = SendContent(kind: .session, to: to, name: prep.title, note: note, session: prep.session)
            let r = try svc.sendToSpace(bus: bus, content: content, scope: nil, session: (prep.session.id, prep.session.cwd))
            sendCache.drop(token)
            return ["id": .string(r.id), "size": .int(Int64(r.size)), "output": .string(r.output)]
        }

        s.register("send.open") { p in
            let bus = try string(p, "bus"), id = try string(p, "id")
            return contentJSON(d, id, try openedSend(svc, bus: bus, id: id))
        }

        s.register("send.resume") { p in
            let bus = try string(p, "bus"), id = try string(p, "id"), profile = try string(p, "profile")
            let dir = ((try string(p, "folder")) as NSString).expandingTildeInPath
            let r = try openedSend(svc, bus: bus, id: id)
            guard let session = r.content.session else { throw AgtError.invalid(L("this send is a file: send.receive")) }
            var notes: [String] = []
            var root = dir
            if let g = session.git {
                if p?["clone"]?.boolValue == true {
                    try Git.clone(g.remote, to: dir)
                    notes.append(L(format: "repository cloned in %@", dir))
                }
                guard let m = Git.matchingRemote(in: dir, url: g.remote) else {
                    throw AgtError.refused(L(format: "%@ is not a clone of %@", dir, g.remote))
                }
                root = m.root
                if let b = g.branch { notes += Git.checkout(branch: b, remote: m.remote, commit: g.commit, in: m.root) }
                else { notes.append(L("the sender had not pushed their branch: the clone stays on its current branch")) }
            }
            let imported = try transfer.importSession(session, profile: profile, root: root)
            dropIfReceived(svc, bus: bus, id: id, r)
            recordReceived(d, id, ["type": "session", "command": .string(imported.resume_command), "session": .string(session.id)])
            var o: [String: JSONValue] = ["action": .string(imported.action), "profile": .string(imported.profile), "folder": .string(imported.cwd),
                                          "command": .string(imported.resume_command), "session": .string(session.id),
                                          "git": .array(notes.map { .string($0) })]
            if let b = imported.backup { o["backup"] = .string(b) }
            if p?["open"]?.boolValue == true {
                do {
                    let setup = try d.db.read { try CurrentSetup.load($0) }
                    let out = try lifecycle.newTab(command: Lifecycle.resume(imported.resume_command, model: setup.model, effort: setup.effort), ask: false, localOK: p?["local_ok"]?.boolValue ?? false)
                    o.merge(outcome(out)) { a, _ in a }
                } catch {
                    o["open_error"] = .string("\(error)")
                }
            }
            return .object(o)
        }

        s.register("send.receive") { p in
            let bus = try string(p, "bus"), id = try string(p, "id")
            let r = try openedSend(svc, bus: bus, id: id)
            guard r.content.kind == .file, let data = r.content.file else { throw AgtError.invalid(L("this send is a session: send.resume")) }
            let fm = FileManager.default
            let wanted = (p?["destination"]?.stringValue).map { ($0 as NSString).expandingTildeInPath }
                ?? (NSHomeDirectory() as NSString).appendingPathComponent("Downloads")
            let name = (r.content.name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
            guard !name.isEmpty, name != ".", name != ".." else { throw AgtError.invalid(L("invalid file name")) }
            var isDir: ObjCBool = false
            var target: String
            if fm.fileExists(atPath: wanted, isDirectory: &isDir), isDir.boolValue {
                target = (wanted as NSString).appendingPathComponent(name)
                let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                var n = 2
                while fm.fileExists(atPath: target) {
                    target = (wanted as NSString).appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                    n += 1
                }
            } else {
                guard !fm.fileExists(atPath: wanted) else { throw AgtError.refused(L(format: "%@ already exists", wanted)) }
                guard fm.fileExists(atPath: (wanted as NSString).deletingLastPathComponent) else { throw AgtError.notFound(L(format: "folder for %@ not found", wanted)) }
                target = wanted
            }
            try data.write(to: URL(fileURLWithPath: target), options: .withoutOverwriting)
            Quarantine.mark(URL(fileURLWithPath: target))
            dropIfReceived(svc, bus: bus, id: id, r)
            recordReceived(d, id, ["type": "fichier", "path": .string(target)])
            return ["path": .string(target), "size": .int(Int64(data.count)), "from": .string(r.author)]
        }

        s.register("send.received") { _ in
            .object(receivedSends(d).mapValues { .object($0) })
        }
    }
}
