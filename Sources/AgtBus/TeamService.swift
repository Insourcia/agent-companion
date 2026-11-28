import AgtCore
import Foundation
import GRDB

/// Module équipe du démon, étape « observer » : chaque minute, publie dans
/// le seau la carte de chaque session éligible (au changement, au plus une fois par minute, et toutes les 6 h
/// pour rester loin du TTL), retire celles qui ne doivent plus y être, lit les cartes des collègues toutes les
/// deux minutes, et note les rapprochements dans `team_matches`. Rien n'est affiché ni notifié.
///
/// Espace d'équipe (`TeamSpace`) : la description rangée sous `_espace` dit quels dépôts l'équipe suit ; le démon
/// l'entretient (`TeamSpaceKeeper`) et publie sa présence (`_membre.<identité>`) tant que l'équipe est activée.
///
/// Garde-fous : désactivé par défaut (`team.enabled`) ; seuls les dépôts suivis publient ; une session discrète ne
/// publie pas ; le seau n'est jamais créé d'office (création de l'espace, sur demande) ; un membre ne retire que
/// ses propres clés.
public final class TeamService: @unchecked Sendable {
    public static let defaultBucket = "agco-equipe"

    public struct Status: Codable, Sendable, Equatable {
        /// `desactive`, `sans_bus`, `seau_absent`, `injoignable`, `actif`.
        public var state: String
        public var detail: String?
        public var bus: String?
        public var bucket: String
        public var identity: String?
        public var published: Int
        public var colleagues: Int
        public var lastSync: Int64?
        /// Nom de l'espace, s'il est décrit dans le seau.
        public var space: String? = nil
        /// Règles suivies : celles de l'espace que ce Mac suit, plus ses ajouts.
        public var rules: [String] = []
        /// Règles de l'espace qui attendent un accord sur ce Mac (`TeamSpaceAccepted`).
        public var pending: [String]? = nil
    }

    let db: DatabasePool
    let natsPath: String
    public let bucket: String
    /// Bus qui porte le seau, d'après le réglage `team.bus` (nil : aucun bus utilisable).
    public var resolveBus: (TeamSettings) -> BusConfig? = { _ in nil }
    /// Canal chiffré d'un bus d'équipe de l'espace (`BusConfig.espace`).
    public var espaceChannel: (BusConfig) -> EspaceChannel? = { _ in nil }
    /// Dépôt d'un dossier ; remplaçable dans les tests.
    public var repoInfo: (String) -> TeamRepoInfo? = { TeamGit.info(cwd: $0) }
    public var onChange: ([String]) -> Void = { _ in }

    let q = DispatchQueue(label: "agco.team")
    private var timer: DispatchSourceTimer?
    private var repoCache: [String: (info: TeamRepoInfo?, at: Int64)] = [:]
    private var others: [TeamCard] = []
    private var lastFetch: Int64 = 0
    private var status: Status
    /// Lu hors de la file du service (méthode `team.space`) : protégé par un verrou plutôt que par la file, pour ne
    /// pas attendre la fin d'un passage.
    private let lock = NSLock()
    private var knownSpace: (bus: String, space: TeamSpace)?
    private var othersSnapshot: [TeamCard] = []
    static let repoCacheMs: Int64 = 10 * 60_000
    static let fetchEveryMs: Int64 = 2 * 60_000
    static let presenceKey = "team.presence"

    public init(db: DatabasePool, natsPath: String, bucket: String = TeamService.defaultBucket) {
        self.db = db
        self.natsPath = natsPath
        self.bucket = bucket
        status = Status(state: "desactive", bucket: bucket, published: 0, colleagues: 0)
    }

    public func start() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 20, repeating: 60)
        t.setEventHandler { [weak self] in self?.tickLogged() }
        t.resume()
        timer = t
    }

    /// Réglages changés : un passage tout de suite (activation, retrait d'un dépôt, session rendue discrète).
    public func refresh() { q.async { self.lastFetch = 0; self.tickLogged() } }

    public func currentStatus() -> Status { q.sync { status } }

    private func tickLogged() {
        do { try tick(now: nowMs()) } catch {
            AgtLog.shared.error("équipe : \(error)")
        }
    }

    /// Bus des cartes : le bus choisi s'il est actif, sinon la première équipe de l'espace, sinon le premier bus
    /// d'équipe actif. Jamais le bus local sans le choisir.
    public static func pickBus(_ active: [BusConfig], chosen: String?) -> BusConfig? {
        if let name = chosen, let c = active.first(where: { $0.name == name }) { return c }
        return active.first { $0.espace != nil } ?? active.first { !$0.local }
    }

    /// Seau des cartes d'un bus : en clair pour un bus d'équipe, chiffré pour une équipe de l'espace. Jamais de
    /// repli en clair sur le seau d'une équipe de l'espace.
    func kv(_ c: BusConfig) throws -> any TeamCardStore {
        guard c.espace != nil else { return TeamKV(nats: natsPath, conn: c.conn, bucket: bucket) }
        guard let ch = espaceChannel(c) else { throw AgtError.refused("équipe de l'espace \(c.label) : canal chiffré indisponible") }
        return EspaceKV(nats: natsPath, conn: c.conn, channel: ch)
    }

    func bucketName(_ c: BusConfig) -> String { c.espace != nil ? EspaceChannel.cardsBucket : bucket }

    private func setStatus(_ s: Status) {
        if s.state != status.state { AgtLog.shared.info("équipe : \(s.state)\(s.detail.map { " (\($0))" } ?? "")") }
        status = s
    }

    // MARK: Passage

    /// Un passage complet. Appelé sur la file du service (ou directement par les tests).
    public func tick(now: Int64) throws {
        let settings = try db.read { try TeamSettings.load($0) }
        var st = Status(state: "actif", bucket: bucket, published: 0, colleagues: 0, lastSync: status.lastSync)
        guard settings.enabled else {
            try withdrawAll(settings: settings)
            st.state = "desactive"
            setStatus(st)
            return
        }
        guard let c = resolveBus(settings) else {
            st.state = "sans_bus"
            st.detail = settings.bus.map { "bus \($0) introuvable ou inactif" } ?? "aucun bus d'équipe activé"
            setStatus(st)
            return
        }
        st.bus = c.name; st.identity = c.identity; st.bucket = bucketName(c)
        let store = try kv(c)
        let (exists, err) = store.bucketState()
        guard exists else {
            st.state = err == nil ? "seau_absent" : "injoignable"
            st.detail = err ?? "seau \(store.bucket) absent du bus \(c.name) : choisir les dépôts suivis (Réglages › Équipe, onglet Fonctions)"
            setStatus(st)
            return
        }

        // L'espace d'abord : un membre qui vient de rejoindre publie dès ce passage les dépôts de l'espace.
        let fetchDue = now - lastFetch >= Self.fetchEveryMs
        if fetchDue { maintainSpace(store, bus: c, now: now, status: &st) }
        let space = try spaceRules(bus: c)
        st.space = space?.name
        let fromSpace = try followedRules(space, bus: c, signed: store.spaceSignedByAdmin, adopt: true)
        st.rules = TeamRules.effective(space: fromSpace.followed, local: settings.repos)
        st.pending = fromSpace.pending.isEmpty ? nil : fromSpace.pending

        let mine = try publish(settings: settings, rules: st.rules, bus: c, store: store, now: now, status: &st)
        if fetchDue {
            do {
                others = try fetchOthers(store, me: c.identity, now: now)
                lastFetch = now
                lock.withLock { othersSnapshot = others }
            } catch {
                st.state = "injoignable"; st.detail = "\(error)"
            }
        }
        publishPresence(settings: settings, bus: c, store: store, cards: st.published, now: now, status: &st)
        st.colleagues = Set(others.map(\.person)).count
        let matches = TeamMatcher.matchAll(mine: mine, others: others)
        try db.write { db in
            try TeamMatchStore.record(db, matches, now: now)
            try TeamMatchStore.prune(db, now: now)
        }
        if st.state == "actif" { st.lastSync = now }
        setStatus(st)
        if !matches.isEmpty { onChange(["team_matches"]) }
    }

    /// Entretien de `_espace` (`TeamSpaceKeeper`) et copie locale à jour.
    private func maintainSpace(_ store: any TeamCardStore, bus c: BusConfig, now: Int64, status st: inout Status) {
        do {
            let cached = try db.read { try TeamSpaceCache.load($0, bus: c.name, bucket: bucketName(c)) }
            let o = try TeamSpaceKeeper.maintain(store, cached: cached.map { Data($0.value.utf8) }, now: now)
            if o.action != .none { AgtLog.shared.info("équipe : description de l'espace \(o.action.rawValue) (bus \(c.name))") }
            // Une description d'un format inconnu (version future) n'écrase pas la copie locale.
            if let e = o.entry, o.space != nil { try remember(e, bus: c) }
        } catch {
            st.state = "injoignable"; st.detail = (error as? AgtError)?.message ?? "\(error)"
        }
    }

    /// Garde la dernière description lue : en mémoire pour les règles, et en copie locale pour la recréer.
    private func remember(_ e: TeamKVEntry, bus c: BusConfig) throws {
        guard let space = TeamSpace.decode(e.value) else { return }
        let cache = TeamSpaceCache(bus: c.name, bucket: bucketName(c), value: String(decoding: e.value, as: UTF8.self), revision: e.revision)
        // Écrite seulement quand elle change : la lecture revient toutes les deux minutes.
        if try db.read({ try TeamSpaceCache.load($0, bus: c.name, bucket: bucketName(c)) }) != cache {
            try db.write { try cache.save($0) }
        }
        lock.withLock { knownSpace = (c.name, space) }
    }

    /// Règles de l'espace que ce Mac suit, et celles qui attendent son accord. Une description signée par un admin
    /// (équipe de l'espace) est suivie telle quelle. Sur un bus en clair, où quiconque écrit dans le seau peut la
    /// changer, ce Mac suit les règles qu'il a acceptées (`TeamSpaceAccepted`). `adopt` : à la première rencontre
    /// d'un espace (ce Mac vient de le rejoindre), ses règles du moment sont acceptées.
    func followedRules(_ space: TeamSpace?, bus c: BusConfig, signed: Bool, adopt: Bool) throws -> (followed: [String], pending: [String]) {
        guard let space else { return ([], []) }
        if signed { return (space.repos, []) }
        if let a = try db.read({ try TeamSpaceAccepted.load($0, bus: c.name, bucket: bucketName(c)) }) {
            return TeamSpaceAccepted.split(space.repos, accepted: a.rules)
        }
        if adopt { try accept(space.repos, bus: c) }
        return (space.repos, [])
    }

    private func accept(_ rules: [String], bus c: BusConfig) throws {
        let a = TeamSpaceAccepted(bus: c.name, bucket: bucketName(c), rules: rules)
        try db.write { try a.save($0) }
    }

    /// Accepte de suivre les règles actuelles de l'espace (bouton des réglages, après qu'un autre en a ajouté).
    @discardableResult
    public func acceptSpaceRules() throws -> [String] {
        let (c, store) = try target()
        guard let e = try store.entry(TeamKeys.space), let s = TeamSpace.decode(e.value) else {
            throw AgtError.notFound("aucun espace lisible dans le seau \(store.bucket) du bus \(c.name)")
        }
        try accept(s.repos, bus: c)
        try remember(e, bus: c)
        AgtLog.shared.info("équipe : règles de l'espace acceptées sur ce Mac (\(s.repos.count))")
        return s.repos
    }

    /// Description connue pour ce bus : la dernière lue, sinon la copie locale (bus injoignable, démon relancé).
    func spaceRules(bus c: BusConfig) throws -> TeamSpace? {
        if let k = lock.withLock({ knownSpace }), k.bus == c.name { return k.space }
        return try db.read { try TeamSpaceCache.load($0, bus: c.name, bucket: bucketName(c)) }?.space
    }

    // MARK: Cartes

    /// Cartes de ses sessions éligibles, dans les dépôts suivis (`rules`), hors sessions discrètes.
    public func cards(settings: TeamSettings, rules: [String], identity: String, now: Int64, inputs: [TeamCardInput]) -> [String: TeamCard] {
        var out: [String: TeamCard] = [:]
        let discreet = Set(settings.discreet)
        for i in inputs where TeamCards.eligible(i, now: now) && !discreet.contains(i.session) {
            guard let repo = repo(for: i, now: now), TeamRules.follows(repo.remote, rules: rules) else { continue }
            out[i.session] = TeamCards.build(i, repo: repo, person: identity, name: settings.name, now: now)
        }
        return out
    }

    /// Dépôt d'une session : le premier de ses dossiers (processus vivant, session, projet) qui est dans un dépôt.
    func repo(for i: TeamCardInput, now: Int64) -> TeamRepoInfo? {
        for cwd in i.cwds { if let r = repo(cwd, now: now) { return r } }
        return nil
    }

    func repo(_ cwd: String, now: Int64) -> TeamRepoInfo? {
        if let c = repoCache[cwd], now - c.at < Self.repoCacheMs { return c.info }
        let info = repoInfo(cwd)
        repoCache[cwd] = (info, now)
        return info
    }

    private func publish(settings: TeamSettings, rules: [String], bus c: BusConfig, store: any TeamCardStore, now: Int64,
                         status st: inout Status) throws -> [TeamCard] {
        let published = try db.read { db in
            try Row.fetchAll(db, sql: "SELECT session_id, bus, key, hash, published_at FROM team_published").map {
                (session: $0["session_id"] as String, bus: $0["bus"] as String, key: $0["key"] as String,
                 hash: $0["hash"] as String, at: $0["published_at"] as Int64)
            }
        }
        let bySession = Dictionary(published.map { ($0.session, $0) }, uniquingKeysWith: { a, _ in a })
        let inputs = try db.read { try TeamCards.inputs($0, now: now, alsoSessions: published.map(\.session)) }
        let cards = cards(settings: settings, rules: rules, identity: c.identity, now: now, inputs: inputs)
        for i in inputs {
            // Une carte publiée sur un autre bus (réglage changé) n'est plus suivie ici : le TTL l'efface là-bas.
            let prev = bySession[i.session].flatMap { $0.bus == c.name ? $0 : nil }
            let card = cards[i.session]
            switch TeamPublish.decide(card: card, publishedHash: prev?.hash, publishedAt: prev?.at, now: now) {
            case .keep: break
            case .put:
                guard let card else { break }
                do {
                    try store.put(card.key, try card.encoded())
                    // Identité changée sur le bus : l'ancienne clé de cette carte ne sert plus.
                    if let old = prev?.key, old != card.key, !TeamKeys.isReserved(old) { try? store.delete(old) }
                    try db.write { db in
                        try db.execute(sql: """
                            INSERT INTO team_published(session_id, bus, key, hash, published_at) VALUES(?,?,?,?,?)
                            ON CONFLICT(session_id) DO UPDATE SET bus=excluded.bus, key=excluded.key, hash=excluded.hash, published_at=excluded.published_at
                            """, arguments: [i.session, c.name, card.key, card.contentHash, now])
                    }
                } catch {
                    st.state = "injoignable"; st.detail = "\(error)"
                }
            case .delete:
                guard let prev else { break }
                do {
                    if !TeamKeys.isReserved(prev.key) { try store.delete(prev.key) }
                    try db.write { try $0.execute(sql: "DELETE FROM team_published WHERE session_id=?", arguments: [i.session]) }
                } catch {
                    st.state = "injoignable"; st.detail = "\(error)"
                }
            }
        }
        // Lignes d'un autre bus : oubliées, leur carte expire seule.
        try db.write { try $0.execute(sql: "DELETE FROM team_published WHERE bus != ?", arguments: [c.name]) }
        st.published = try db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM team_published") ?? 0 }
        return Array(cards.values)
    }

    /// Cartes des collègues : toutes les clés du seau qui ne sont ni les siennes ni réservées (`_espace`,
    /// `_membre.…`, `_verif.…`), encore rafraîchies.
    func fetchOthers(_ store: any TeamCardStore, me: String, now: Int64) throws -> [TeamCard] {
        let prefix = TeamCard.keyPart(me) + "."
        var out: [TeamCard] = []
        for (k, text) in try store.all() where !k.hasPrefix(prefix) && !TeamKeys.isReserved(k) {
            guard let card = TeamCard.decode(text), card.key == k,
                  now - card.updatedAt < TeamCards.staleMs else { continue }
            out.append(card)
        }
        return out
    }

    // MARK: Présence

    struct PresenceRecord: Codable {
        var bus: String
        var key: String
        var hash: String
        var cards: Int
        var at: Int64
    }

    private func presenceRecord() throws -> PresenceRecord? {
        try db.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [Self.presenceKey])
                .flatMap { try? JSONDecoder().decode(PresenceRecord.self, from: Data($0.utf8)) }
        }
    }

    private func savePresenceRecord(_ r: PresenceRecord?) throws {
        try db.write { db in
            if let r {
                let v = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [Self.presenceKey, v])
            } else {
                try db.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [Self.presenceKey])
            }
        }
    }

    /// Présence `_membre.<identité>` : à l'activation, toutes les 6 h, au changement de nom ou de version, et quand
    /// le nombre de cartes change (au plus une fois par demi-heure).
    private func publishPresence(settings: TeamSettings, bus c: BusConfig, store: any TeamCardStore, cards: Int, now: Int64, status st: inout Status) {
        let p = TeamPresence(person: c.identity, name: settings.name.isEmpty ? c.identity : settings.name,
                             version: AgtIdentity.version, cards: cards, updatedAt: now)
        do {
            let rec = try presenceRecord()
            let prev = rec.flatMap { $0.bus == c.name && $0.key == p.key ? (hash: $0.hash, cards: $0.cards, at: $0.at) : nil }
            guard TeamPresence.shouldPublish(p, published: prev, now: now) else { return }
            try store.put(p.key, try p.encoded())
            try savePresenceRecord(PresenceRecord(bus: c.name, key: p.key, hash: p.identityHash, cards: cards, at: now))
        } catch {
            st.state = "injoignable"; st.detail = (error as? AgtError)?.message ?? "\(error)"
        }
    }

    /// Équipe désactivée : ses cartes et sa présence quittent le seau (au mieux ; le TTL fait le reste si le bus ne
    /// répond pas). Seulement ses propres clés : jamais `_espace`, jamais la clé d'un autre membre.
    private func withdrawAll(settings: TeamSettings) throws {
        let rows = try db.read { try Row.fetchAll($0, sql: "SELECT session_id, bus, key FROM team_published") }
        let presence = try presenceRecord()
        guard !rows.isEmpty || presence != nil else { return }
        let c = resolveBus(settings)
        if let c, let store = try? kv(c) {
            for r in rows {
                let bus: String = r["bus"], key: String = r["key"]
                if c.name == bus, TeamKeys.isOwn(key, identity: c.identity), !TeamKeys.isReserved(key) { try? store.delete(key) }
            }
            if let p = presence, p.bus == c.name, p.key == TeamKeys.presence(c.identity) { try? store.delete(p.key) }
        }
        try db.write { try $0.execute(sql: "DELETE FROM team_published") }
        try savePresenceRecord(nil)
        others = []
        lock.withLock { othersSnapshot = [] }
        AgtLog.shared.info("équipe désactivée : \(rows.count) carte(s) et la présence retirées du seau")
    }

    // MARK: Méthodes du démon

    /// Ce que serait la carte d'une session, et pourquoi elle ne partirait pas : à relire avant le premier envoi.
    public func preview(session id: String, now: Int64 = nowMs()) throws -> (card: TeamCard?, reasons: [String]) {
        let settings = try db.read { try TeamSettings.load($0) }
        guard let i = try db.read({ try TeamCards.inputs($0, now: now, alsoSessions: [id]) }).first(where: { $0.session == id }) else {
            throw AgtError.notFound("session \(id) inconnue")
        }
        let c = resolveBus(settings)
        let identity = c?.identity ?? BusService.defaultIdentity
        var reasons: [String] = []
        if !settings.enabled { reasons.append("l'équipe est désactivée") }
        if settings.discreet.contains(id) { reasons.append("session discrète") }
        if !TeamCards.eligible(i, now: now) { reasons.append("session ni vivante ni active depuis 12 h") }
        guard let repo = q.sync(execute: { self.repo(for: i, now: now) }) else {
            let dirs = i.cwds.isEmpty ? "aucun dossier connu" : i.cwds.joined(separator: ", ")
            return (nil, reasons + ["dossier hors d'un dépôt git avec remote (\(dirs))"])
        }
        let fromSpace = try c.map { try followedRules(try spaceRules(bus: $0), bus: $0, signed: $0.espace != nil, adopt: false).followed } ?? []
        let rules = TeamRules.effective(space: fromSpace, local: settings.repos)
        if !TeamRules.follows(repo.remote, rules: rules) { reasons.append("dépôt \(repo.remote) non suivi") }
        return (TeamCards.build(i, repo: repo, person: identity, name: settings.name, now: now), reasons)
    }

    /// Dépôts des projets récents (30 jours), pour proposer les règles de l'espace ou ceux à suivre en plus.
    public func knownRepos(now: Int64 = nowMs()) throws -> [String] {
        let cwds = try db.read { db in
            try String.fetchAll(db, sql: """
                SELECT p.cwd FROM sessions s JOIN projects p ON p.id=s.project_id
                WHERE s.deleted_at IS NULL AND s.last_message_at >= ? GROUP BY p.cwd ORDER BY max(s.last_message_at) DESC LIMIT 60
                """, arguments: [now - 30 * 86_400_000])
        }
        var out: [String] = []
        for cwd in cwds {
            if let r = q.sync(execute: { self.repo(cwd, now: now) })?.remote, !out.contains(r) { out.append(r) }
        }
        return out.sorted()
    }

    /// Bus et seau utilisables pour une action sur l'espace.
    private func target() throws -> (BusConfig, any TeamCardStore) {
        let settings = try db.read { try TeamSettings.load($0) }
        guard let c = resolveBus(settings) else {
            throw AgtError.refused("aucun bus d'équipe actif : activer le bus dans la vue Fils, puis revenir ici")
        }
        return (c, try kv(c))
    }

    /// Crée le seau sur le bus choisi (demande explicite de l'utilisateur).
    public func createBucket() throws -> BusConfig {
        let (c, store) = try target()
        let (exists, err) = store.bucketState()
        if exists { return c }
        if let err { throw AgtError.refused("bus \(c.name) injoignable : \(err)") }
        try store.createBucket()
        AgtLog.shared.info("équipe : seau \(store.bucket) créé sur le bus \(c.name)")
        return c
    }

    /// État de l'espace, lu en direct dans le seau : description, membres, et où en est ce Mac.
    public func spaceView(now: Int64 = nowMs()) throws -> TeamSpaceView {
        let settings = try db.read { try TeamSettings.load($0) }
        let st = currentStatus()
        var v = TeamSpaceView(state: "sans_bus", bucket: bucket,
                              me: .init(enabled: settings.enabled, name: settings.name, status: st.state, published: st.published,
                                        localRules: settings.repos, rules: settings.repos))
        guard let c = resolveBus(settings) else {
            v.detail = settings.bus.map { "bus \($0) introuvable ou inactif" } ?? "aucun bus d'équipe activé"
            return v
        }
        v.bus = c.name; v.identity = c.identity; v.bucket = bucketName(c)
        let store = try kv(c)
        let (exists, err) = store.bucketState()
        guard exists else {
            v.state = err == nil ? "seau_absent" : "injoignable"
            v.detail = err
            return v
        }
        do {
            if let e = try store.entry(TeamKeys.space) {
                v.revision = e.revision; v.writtenAt = e.writtenAt
                if let s = TeamSpace.decode(e.value) {
                    v.state = "pret"; v.space = s
                } else {
                    v.state = "illisible"
                    v.detail = "description de l'espace dans un format inconnu (version plus récente de l'app ?)"
                }
            } else {
                v.state = "sans_espace"
                if settings.enabled, try db.read({ try TeamSpaceCache.load($0, bus: c.name, bucket: bucketName(c)) }) != nil {
                    // Elle a expiré : le prochain passage la recrée depuis la copie de ce Mac (`team.space` le lance).
                    v.detail = "description expirée, recréée au prochain passage depuis la copie de ce Mac"
                }
            }
            let entries = try store.all()
            let keys = entries.map(\.key)
            var presence: [TeamPresence] = []
            for (k, text) in entries where k.hasPrefix(TeamKeys.presencePrefix) {
                guard let p = TeamPresence.decode(Data(text.utf8)), p.key == k else { continue }
                presence.append(p)
            }
            v.members = TeamMember.list(keys: keys, presence: presence, cards: lock.withLock { othersSnapshot }, me: c.identity)
        } catch {
            v.state = "injoignable"; v.detail = (error as? AgtError)?.message ?? "\(error)"
        }
        let space = try v.space ?? spaceRules(bus: c)
        let fromSpace = try followedRules(space, bus: c, signed: store.spaceSignedByAdmin, adopt: false)
        v.me.rules = TeamRules.effective(space: fromSpace.followed, local: settings.repos)
        v.me.pendingRules = fromSpace.pending.isEmpty ? nil : fromSpace.pending
        return v
    }

    /// Crée l'espace : le seau s'il manque, puis sa description, par une création conditionnelle (refusée si une
    /// description existe déjà : on la modifie plutôt).
    public func createSpace(name: String, repos: [String], now: Int64 = nowMs()) throws -> (bus: BusConfig, entry: TeamKVEntry) {
        let (n, r) = try TeamSpace.validate(name: name, repos: repos)
        let (c, store) = try target()
        let (exists, err) = store.bucketState()
        if !exists {
            if let err { throw AgtError.refused("bus \(c.name) injoignable : \(err)") }
            try store.createBucket()
            AgtLog.shared.info("équipe : seau \(store.bucket) créé sur le bus \(c.name)")
        }
        let space = TeamSpace(name: n, repos: r, by: c.identity, at: now)
        do {
            try store.create(TeamKeys.space, try space.encoded())
        } catch TeamKVError.conflict {
            throw AgtError.refused("un espace est déjà décrit dans le seau \(store.bucket) du bus \(c.name) : le modifier plutôt")
        }
        guard let e = try store.entry(TeamKeys.space) else { throw AgtError.internalError("description de l'espace introuvable juste après sa création") }
        try remember(e, bus: c)
        try accept(r, bus: c)
        AgtLog.shared.info("équipe : espace « \(n) » créé sur le bus \(c.name), \(r.count) règle(s)")
        return (c, e)
    }

    /// Modifie le nom ou les règles, par une écriture conditionnelle sur la révision lue. `edition` : celle que
    /// l'utilisateur avait sous les yeux ; si l'espace a été modifié depuis, la modification est refusée.
    public func updateSpace(name: String?, repos: [String]?, edition: Int?, now: Int64 = nowMs()) throws -> (bus: BusConfig, entry: TeamKVEntry) {
        let (c, store) = try target()
        guard let e = try store.entry(TeamKeys.space) else {
            throw AgtError.notFound("aucun espace décrit dans le seau \(store.bucket) du bus \(c.name) : le créer d'abord")
        }
        guard var s = TeamSpace.decode(e.value) else {
            throw AgtError.refused("description de l'espace dans un format inconnu (version plus récente de l'app ?) : rien n'est modifié")
        }
        if let edition, edition != s.edition { throw Self.conflict(s) }
        let (n, r) = try TeamSpace.validate(name: name ?? s.name, repos: repos ?? s.repos)
        guard n != s.name || r != s.repos else { return (c, e) }
        s.name = n; s.repos = r; s.updatedBy = c.identity; s.updatedAt = now; s.edition += 1
        do {
            try store.update(TeamKeys.space, try s.encoded(), revision: e.revision)
        } catch TeamKVError.conflict {
            throw Self.conflict(try store.entry(TeamKeys.space).flatMap { TeamSpace.decode($0.value) })
        }
        guard let ne = try store.entry(TeamKeys.space) else { throw AgtError.internalError("description de l'espace introuvable juste après sa modification") }
        try remember(ne, bus: c)
        try accept(r, bus: c)
        AgtLog.shared.info("équipe : espace « \(n) » modifié (édition \(s.edition)), \(r.count) règle(s)")
        return (c, ne)
    }

    static func conflict(_ latest: TeamSpace?) -> AgtError {
        guard let s = latest else { return AgtError("conflit", "l'espace a changé entre-temps : le relire et recommencer") }
        return AgtError("conflit", "l'espace a été modifié entre-temps par \(s.updatedBy) (édition \(s.edition)) : le relire et recommencer")
    }

    /// « Vérifier l'accès » : écriture, relecture et purge de `_verif.<identité>`, et configuration du seau.
    public func checkAccess() throws -> (bus: BusConfig, check: TeamAccessCheck) {
        let (c, store) = try target()
        let (exists, err) = store.bucketState()
        guard exists else { throw AgtError.refused(err.map { "bus \(c.name) injoignable : \($0)" } ?? "seau \(store.bucket) absent du bus \(c.name)") }
        return (c, store.checkAccess(identity: c.identity))
    }
}
