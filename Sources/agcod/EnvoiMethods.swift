import AgtBus
import AgtCore
import AgtLifecycle
import Foundation
import GRDB

/// Méthodes `envoi.*` du démon (ticket « App : envoyer et reprendre une session ») : préparer l'envoi d'une session
/// (secrets masqués, état git), l'envoyer après relecture, puis chez le collègue l'ouvrir, la reprendre dans un
/// profil et son clone du dépôt, ou recevoir un fichier déposé.
extension Services {
    /// Préparations en attente de relecture, et envois ouverts en attente de reprise : gardés 30 min en mémoire.
    final class EnvoiCache: @unchecked Sendable {
        private let lock = NSLock()
        private var preparations: [String: (prep: Transfer.SendPreparation, at: Int64)] = [:]
        private var opened: [String: (r: EspaceSends.Received, at: Int64)] = [:]
        static let lifeMs: Int64 = 30 * 60_000

        func keep(_ p: Transfer.SendPreparation) -> String {
            let token = EnvoiPointer.newID()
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

        func keepOpened(_ id: String, _ r: EspaceSends.Received) {
            lock.withLock {
                let now = nowMs()
                opened = opened.filter { now - $0.value.at < Self.lifeMs }
                opened[id] = (r, now)
            }
        }

        func opened(_ id: String) -> EspaceSends.Received? {
            lock.withLock { opened[id].flatMap { nowMs() - $0.at < Self.lifeMs ? $0.r : nil } }
        }

        func dropOpened(_ id: String) { lock.withLock { opened[id] = nil } }
    }

    nonisolated(unsafe) static let envoiCache = EnvoiCache()

    /// Envois reçus sur ce Mac : identifiant → date et résultat (commande de reprise, ou chemin du fichier).
    static func receivedURL(_ d: Daemon) -> URL { d.paths.supportDir.appendingPathComponent("envois-recus.json") }

    static func receivedSends(_ d: Daemon) -> [String: [String: JSONValue]] {
        (try? Data(contentsOf: receivedURL(d))).flatMap { try? JSONDecoder().decode([String: [String: JSONValue]].self, from: $0) } ?? [:]
    }

    static func recordReceived(_ d: Daemon, _ id: String, _ info: [String: JSONValue]) {
        var all = receivedSends(d)
        var e = info
        e["le"] = .int(nowMs())
        all[id] = e
        // Au-delà de 30 jours, l'envoi n'existe plus de toute façon dans l'espace.
        all = all.filter { (nowMs() - ($0.value["le"]?.intValue ?? 0)) < 30 * 86_400_000 }
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: receivedURL(d), options: .atomic) }
    }

    static func findingsJSON(_ f: [SecretScan.Finding], cap: Int = 200) -> JSONValue {
        var seen: Set<SecretScan.Finding> = []
        return .array(f.filter { seen.insert($0).inserted }.prefix(cap).map { ["sorte": .string($0.kind), "extrait": .string($0.excerpt)] })
    }

    static func gitJSON(_ g: Git.State?) -> JSONValue {
        guard let g else { return .null }
        var o: [String: JSONValue] = ["racine": .string(g.root), "commit": .string(g.commit), "en_avance": .int(Int64(g.ahead)),
                                      "pousse": .bool(g.pushed), "modifies": .array(g.dirty.map { .string($0) }), "nb_modifies": .int(Int64(g.dirtyCount))]
        if let r = g.remote { o["remote"] = .string(r) }
        if let b = g.branch { o["branche"] = .string(b) }
        if let u = g.upstream { o["amont"] = .string(u) }
        if let c = g.containedIn { o["contenu_dans"] = .string(c) }
        return .object(o)
    }

    /// Équipes de l'espace joignables, et leurs membres à qui envoyer (soi exclu).
    static func sendTargets(_ svc: BusService) -> JSONValue {
        .array(svc.activeConfigs().filter { $0.espace != nil }.compactMap { c in
            guard let ch = svc.espaceChannel(c), let s = try? ch.snapshot() else { return nil }
            let me = s.handle(of: ch.account)
            let members = s.handles.values.filter { $0 != me }.sorted()
            return ["bus": .string(c.name), "nom": .string(c.espace?.teamName ?? c.label), "membres": .array(members.map { .string($0) })]
        })
    }

    /// Dossiers de ce Mac qui sont des clones du dépôt `remote` (d'après les projets connus) : lecture de
    /// `.git/config`, sans lancer git pour chaque projet.
    static func localClones(_ d: Daemon, remote: String) -> [String] {
        let want = Git.normalizedRemote(remote)
        let cwds = (try? d.db.read { db in try String.fetchAll(db, sql: "SELECT DISTINCT cwd FROM projects WHERE cwd IS NOT NULL") }) ?? []
        var roots: Set<String> = [], out: [String] = []
        for cwd in cwds {
            // Les worktrees liés (`.claude/worktrees/…`) ne sont pas proposés : le clone principal suffit.
            guard let (root, urls, linked) = gitConfigRemotes(containing: cwd), !linked, roots.insert(root).inserted else { continue }
            if urls.contains(where: { Git.normalizedRemote($0) == want }) { out.append(root) }
        }
        return out.sorted()
    }

    /// Racine du dépôt qui contient `dir`, les URL de ses remotes lues dans sa configuration, et s'il s'agit d'un
    /// worktree lié (`git worktree add`).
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

    static func contentJSON(_ d: Daemon, _ id: String, _ r: EspaceSends.Received) -> JSONValue {
        let c = r.content
        var o: [String: JSONValue] = ["id": .string(id), "type": .string(c.kind.rawValue), "nom": .string(c.name), "de": .string(r.author),
                                      "a": .string(c.to), "le": .int(c.at)]
        if let n = c.note { o["note"] = .string(n) }
        if let f = c.file { o["taille"] = .int(Int64(f.count)) }
        if let s = c.session {
            var so: [String: JSONValue] = ["id": .string(s.id), "dossier_origine": .string(s.cwd), "masques": .int(Int64(s.masked)),
                                           "taille": .int(Int64(s.size)), "fichiers": .int(Int64(s.files.count))]
            if let t = s.title { so["titre"] = .string(t) }
            if let g = s.git {
                var go: [String: JSONValue] = ["remote": .string(g.remote), "commit": .string(g.commit), "pousse": .bool(g.pushed),
                                               "sous_dossier": .string(g.relDir)]
                if let b = g.branch { go["branche"] = .string(b) }
                if let h = g.rootFromHome { go["depuis_home"] = .string(h) }
                so["git"] = .object(go)
                o["dossiers"] = .array(localClones(d, remote: g.remote).map { .string($0) })
                o["suggestion"] = .string((NSHomeDirectory() as NSString).appendingPathComponent(g.rootFromHome ?? (g.root as NSString).lastPathComponent))
            } else {
                o["dossiers"] = .array(FileManager.default.fileExists(atPath: s.cwd) ? [.string(s.cwd)] : [])
            }
            let here = (try? d.db.read { db in
                try String.fetchAll(db, sql: """
                    SELECT COALESCE(p.label, p.config_dir) FROM session_copies c JOIN profiles p ON p.id=c.profile_id WHERE c.session_id=? AND c.is_subagent=0
                    """, arguments: [s.id])
            }) ?? []
            so["deja_la"] = .array(here.map { .string($0) })
            o["session"] = .object(so)
            o["profils"] = .array(kitProfiles(d).map { ["dossier": .string($0.configDir), "nom": .string($0.displayLabel)] })
        }
        if let rec = receivedSends(d)[id] { o["recu"] = .object(rec) }
        return .object(o)
    }

    /// Envoi ouvert (repris du cache, sinon relu dans l'espace).
    static func openedSend(_ svc: BusService, bus: String, id: String) throws -> EspaceSends.Received {
        if let r = envoiCache.opened(id) { return r }
        guard let r = try svc.espaceSends(bus: bus).fetch(id) else {
            throw AgtError.notFound("envoi introuvable : déjà reçu, retiré, ou expiré (7 jours)")
        }
        envoiCache.keepOpened(id, r)
        return r
    }

    /// Un envoi à une personne est effacé de l'espace dès qu'elle l'a reçu (pas quand l'expéditeur le relit).
    static func dropIfReceived(_ svc: BusService, bus: String, id: String, _ r: EspaceSends.Received) {
        envoiCache.dropOpened(id)
        guard r.content.to != "all", let sends = try? svc.espaceSends(bus: bus), (try? sends.channel.myHandle()) == r.content.to else { return }
        do { try sends.delete(id) } catch { AgtLog.shared.info("envoi \(id.prefix(8)) : effacement impossible (\(error)) ; il expirera seul") }
    }

    static func registerEnvoiMethods(_ d: Daemon, _ svc: BusService) {
        let s = d.server

        s.register("envoi.preparer") { p in
            let id = try d.resolveSession(try string(p, "session"))
            let prep = try transfer.prepareSend(id, maskDoubtful: p?["masquer_douteux"]?.boolValue ?? false)
            let token = envoiCache.keep(prep)
            return ["preparation": .string(token), "session": .string(id), "titre": .string(prep.title), "en_cours": .bool(prep.live),
                    "taille": .int(Int64(prep.session.size)), "fichiers": .int(Int64(prep.session.files.count)),
                    "dossier": .string(prep.session.cwd), "git": gitJSON(prep.git),
                    "masques": findingsJSON(prep.masked), "nb_masques": .int(Int64(prep.masked.count)),
                    "douteux": findingsJSON(prep.doubtful), "nb_douteux": .int(Int64(prep.doubtful.count)),
                    "equipes": sendTargets(svc)]
        }

        // Pousser la branche de la session avant l'envoi, à la demande (le collègue la récupère par git).
        s.register("envoi.pousser") { p in
            let id = try d.resolveSession(try string(p, "session"))
            let recorded = try d.db.read { db in try String.fetchOne(db, sql: "SELECT git_branch FROM sessions WHERE id=?", arguments: [id]) }
            guard let cwd = try lifecycle.target(id).cwd, let st = Git.state(of: cwd, branch: recorded) else { throw AgtError.refused("dossier hors d'un dépôt git") }
            guard let branch = st.branch else { throw AgtError.refused("HEAD détaché : se placer sur une branche d'abord") }
            guard let remote = st.remoteName else { throw AgtError.refused("aucun remote : rien où pousser") }
            // La branche de la session, qu'elle soit en place ou non ; jamais de force.
            let args = st.upstream.map { ["push", remote, "refs/heads/\(branch):refs/heads/\($0)"] } ?? ["push", "-u", remote, "refs/heads/\(branch):refs/heads/\(branch)"]
            let r = Git.run(args, in: st.root, timeout: 300)
            guard r.status == 0 else { throw AgtError.refused("git push a échoué : \(r.out.suffix(400))") }
            return ["sortie": .string(String(r.out.suffix(1000))), "git": gitJSON(Git.state(of: cwd, branch: recorded))]
        }

        s.register("envoi.envoyer") { p in
            let token = try string(p, "preparation"), bus = try string(p, "bus"), to = try string(p, "a")
            guard to != "all" else { throw AgtError.invalid("une session s'envoie à une personne") }
            guard let prep = envoiCache.preparation(token) else { throw AgtError.refused("préparation expirée : relancer la relecture") }
            let note = p?["note"]?.stringValue.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            let content = EnvoiContent(kind: .session, to: to, name: prep.title, note: note, session: prep.session)
            let r = try svc.sendEspace(bus: bus, content: content, scope: nil, session: (prep.session.id, prep.session.cwd))
            envoiCache.drop(token)
            return ["id": .string(r.id), "taille": .int(Int64(r.size)), "sortie": .string(r.output)]
        }

        s.register("envoi.ouvrir") { p in
            let bus = try string(p, "bus"), id = try string(p, "id")
            return contentJSON(d, id, try openedSend(svc, bus: bus, id: id))
        }

        s.register("envoi.reprendre") { p in
            let bus = try string(p, "bus"), id = try string(p, "id"), profile = try string(p, "profil")
            let dir = ((try string(p, "dossier")) as NSString).expandingTildeInPath
            let r = try openedSend(svc, bus: bus, id: id)
            guard let session = r.content.session else { throw AgtError.invalid("cet envoi est un fichier : envoi.recevoir") }
            var notes: [String] = []
            var root = dir
            if let g = session.git {
                if p?["cloner"]?.boolValue == true {
                    try Git.clone(g.remote, to: dir)
                    notes.append("dépôt cloné dans \(dir)")
                }
                guard let m = Git.matchingRemote(in: dir, url: g.remote) else {
                    throw AgtError.refused("\(dir) n'est pas un clone de \(g.remote)")
                }
                root = m.root
                if let b = g.branch { notes += Git.checkout(branch: b, remote: m.remote, commit: g.commit, in: m.root) }
                else { notes.append("l'expéditeur n'avait pas poussé sa branche : le clone reste sur sa branche actuelle") }
            }
            let imported = try transfer.importSession(session, profile: profile, root: root)
            dropIfReceived(svc, bus: bus, id: id, r)
            recordReceived(d, id, ["type": "session", "commande": .string(imported.resume_command), "session": .string(session.id)])
            var o: [String: JSONValue] = ["action": .string(imported.action), "profil": .string(imported.profile), "dossier": .string(imported.cwd),
                                          "commande": .string(imported.resume_command), "session": .string(session.id),
                                          "git": .array(notes.map { .string($0) })]
            if let b = imported.backup { o["sauvegarde"] = .string(b) }
            if p?["ouvrir"]?.boolValue == true {
                do {
                    let out = try lifecycle.newTab(command: imported.resume_command, ask: false, localOK: p?["local_ok"]?.boolValue ?? false)
                    o.merge(outcome(out)) { a, _ in a }
                } catch {
                    o["erreur_ouverture"] = .string("\(error)")
                }
            }
            return .object(o)
        }

        s.register("envoi.recevoir") { p in
            let bus = try string(p, "bus"), id = try string(p, "id")
            let r = try openedSend(svc, bus: bus, id: id)
            guard r.content.kind == .fichier, let data = r.content.file else { throw AgtError.invalid("cet envoi est une session : envoi.reprendre") }
            let fm = FileManager.default
            let wanted = (p?["destination"]?.stringValue).map { ($0 as NSString).expandingTildeInPath }
                ?? (NSHomeDirectory() as NSString).appendingPathComponent("Downloads")
            let name = (r.content.name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
            guard !name.isEmpty, name != ".", name != ".." else { throw AgtError.invalid("nom de fichier invalide") }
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
                guard !fm.fileExists(atPath: wanted) else { throw AgtError.refused("\(wanted) existe déjà") }
                guard fm.fileExists(atPath: (wanted as NSString).deletingLastPathComponent) else { throw AgtError.notFound("dossier de \(wanted) introuvable") }
                target = wanted
            }
            try data.write(to: URL(fileURLWithPath: target), options: .withoutOverwriting)
            Quarantine.mark(URL(fileURLWithPath: target))
            dropIfReceived(svc, bus: bus, id: id, r)
            recordReceived(d, id, ["type": "fichier", "chemin": .string(target)])
            return ["chemin": .string(target), "taille": .int(Int64(data.count)), "de": .string(r.author)]
        }

        s.register("envoi.recus") { _ in
            .object(receivedSends(d).mapValues { .object($0) })
        }
    }
}
