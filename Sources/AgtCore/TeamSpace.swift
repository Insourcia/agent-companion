import CryptoKit
import Foundation
import GRDB

/// Espace d'équipe : le seau des cartes sur un bus d'équipe, plus une description de l'espace rangée dans le seau
/// lui-même (clé `_espace`) : son nom et les dépôts qu'il suit. Un collègue qui rejoint n'a donc rien à taper : il
/// choisit le bus et coche « Participer », les règles de dépôts viennent du seau.
///
/// Clés réservées du seau, toutes préfixées par `_` (jamais des cartes, jamais rapprochées) :
/// - `_espace` : la description (`TeamSpace`), entretenue par les membres actifs ;
/// - `_membre.<identité>` : la présence de chaque membre actif (`TeamPresence`) ;
/// - `_verif.<identité>` : la clé d'essai de « Vérifier l'accès », écrite, relue puis purgée.
public enum TeamKeys {
    public static let space = "_espace"
    public static let presencePrefix = "_membre."
    public static let checkPrefix = "_verif."

    /// Une clé réservée n'est jamais une carte : ni lue comme telle, ni rapprochée, ni retirée par un autre membre.
    public static func isReserved(_ key: String) -> Bool { key.hasPrefix("_") }

    public static func presence(_ identity: String) -> String { presencePrefix + TeamCard.keyPart(identity) }
    public static func check(_ identity: String) -> String { checkPrefix + TeamCard.keyPart(identity) }

    /// Clés qui appartiennent à ce membre : ses cartes et sa présence. Les seules qu'il ait le droit de retirer.
    public static func isOwn(_ key: String, identity: String) -> Bool {
        let me = TeamCard.keyPart(identity)
        return key.hasPrefix(me + ".") || key == presence(identity) || key == check(identity)
    }

    /// Identité propriétaire d'une clé de carte (`<identité>.<session>`), nil pour une clé réservée.
    public static func cardOwner(_ key: String) -> String? {
        guard !isReserved(key), let dot = key.firstIndex(of: ".") else { return nil }
        return String(key[..<dot])
    }
}

/// Règles de dépôts : une URL de dépôt exacte (`gitlab.com/acme/app`), ou un espace de noms
/// (`gitlab.com/acme`) qui suit tous les dépôts du groupe, sous-groupes compris.
public enum TeamRules {
    /// Au plus 200 règles par espace : la description doit tenir dans une valeur du seau.
    public static let maxRules = 200

    /// Règle normalisée comme une URL de remote (`hôte/chemin`). nil si illisible ou réduite à l'hôte.
    public static func normalize(_ raw: String) -> String? { TeamRepo.normalize(raw) }

    /// Le dépôt est-il couvert par la règle ? Égalité, ou préfixe arrêté à une limite de segment :
    /// `gitlab.com/acme` couvre `gitlab.com/acme/data/ingest`, pas `gitlab.com/acme-perso/x`.
    /// Sans casse : GitLab et GitHub ne distinguent pas `Acme` d'`acme`.
    public static func matches(_ remote: String, rule: String) -> Bool {
        let r = remote.lowercased(), p = rule.lowercased()
        return r == p || r.hasPrefix(p + "/")
    }

    public static func follows(_ remote: String, rules: [String]) -> Bool { rules.contains { matches(remote, rule: $0) } }

    /// Règles suivies : celles de l'espace, plus les ajouts locaux de ce Mac (`team.repos`), sans doublon.
    public static func effective(space: [String], local: [String]) -> [String] {
        var out: [String] = []
        for r in space + local where !out.contains(where: { $0.lowercased() == r.lowercased() }) { out.append(r) }
        return out
    }

    /// Règles saisies : normalisées, sans doublon. Refuse une règle illisible ou une liste trop longue.
    public static func validate(_ raw: [String]) throws -> [String] {
        var out: [String] = []
        for r in raw {
            let t = r.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            guard let n = normalize(t) else { throw AgtError.invalid("règle de dépôt illisible : \(t) (attendu hôte/groupe ou URL de dépôt)") }
            if !out.contains(where: { $0.lowercased() == n.lowercased() }) { out.append(n) }
        }
        guard out.count <= maxRules else { throw AgtError.invalid("\(out.count) règles : \(maxRules) au plus") }
        return out
    }

    /// Espace de noms proposé à partir des dépôts connus de l'utilisateur.
    public struct Proposal: Codable, Sendable, Equatable, Identifiable {
        public var id: String { rule }
        /// `gitlab.com/acme/data`.
        public var rule: String
        public var host: String
        /// Chemin sous l'hôte : `acme/data`.
        public var path: String
        /// 1 pour un groupe de premier niveau, 2 pour un sous-groupe…
        public var depth: Int
        /// Dépôts connus couverts par cette règle.
        public var repos: [String]
    }

    /// Groupes et sous-groupes des dépôts connus : chaque espace de noms qui contient au moins un dépôt, avec ses
    /// dépôts, rangés par hôte puis par chemin. Un dépôt posé directement sous l'hôte n'a pas d'espace de noms.
    public static func proposals(_ repos: [String]) -> [Proposal] {
        var byRule: [String: Proposal] = [:]
        for repo in Set(repos) {
            let parts = repo.split(separator: "/").map(String.init)
            guard parts.count >= 3 else { continue }
            for depth in 1..<(parts.count - 1) {
                let path = parts[1...depth].joined(separator: "/")
                let rule = "\(parts[0])/\(path)"
                byRule[rule, default: Proposal(rule: rule, host: parts[0], path: path, depth: depth, repos: [])].repos.append(repo)
            }
        }
        return byRule.values.map { var p = $0; p.repos.sort(); return p }
            .sorted { ($0.host, $0.path) < ($1.host, $1.path) }
    }
}

/// Description de l'espace, sous la clé `_espace` du seau.
public struct TeamSpace: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var v: Int
    public var name: String
    /// Règles de dépôts (`TeamRules`).
    public var repos: [String]
    /// Identités sur le bus (`BUS_ID`) : c'est ce qui signe un accès au bus ; l'app montre le nom affiché du membre.
    public var createdBy: String
    public var createdAt: Int64
    public var updatedBy: String
    public var updatedAt: Int64
    /// Numéro de la modification, +1 à chaque édition (jamais à l'entretien). Si l'entrée a expiré puis été recréée
    /// depuis une copie plus ancienne, le membre qui a une édition plus récente du même espace la remet.
    public var edition: Int

    enum CodingKeys: String, CodingKey {
        case v, name, repos, edition
        case createdBy = "created_by", createdAt = "created_at", updatedBy = "updated_by", updatedAt = "updated_at"
    }

    public init(name: String, repos: [String], by: String, at: Int64) {
        v = Self.currentVersion; self.name = name; self.repos = repos
        createdBy = by; createdAt = at; updatedBy = by; updatedAt = at; edition = 1
    }

    /// Même espace (même création), quelle que soit l'édition.
    public func sameSpace(_ o: TeamSpace) -> Bool { createdAt == o.createdAt && createdBy == o.createdBy }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    /// Description lue dans le seau ; nil si elle n'est pas d'un format connu (version future, valeur étrangère).
    public static func decode(_ data: Data) -> TeamSpace? {
        guard let s = try? JSONDecoder().decode(TeamSpace.self, from: data), s.v == currentVersion, !s.name.isEmpty else { return nil }
        return s
    }

    /// Nom et règles saisis : nom d'une ligne (60 caractères), au moins une règle.
    public static func validate(name: String, repos: [String]) throws -> (name: String, repos: [String]) {
        let n = oneLine(name, max: 60)
        guard !n.isEmpty else { throw AgtError.invalid("nom de l'espace attendu") }
        let r = try TeamRules.validate(repos)
        guard !r.isEmpty else { throw AgtError.invalid("au moins une règle de dépôt attendue (hôte/groupe ou URL de dépôt)") }
        return (n, r)
    }
}

/// Présence d'un membre actif, sous la clé `_membre.<identité>`.
public struct TeamPresence: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var v: Int
    public var person: String
    public var name: String
    /// Version de l'app du membre : dit qui doit mettre à jour quand le format change.
    public var version: String
    public var cards: Int
    public var updatedAt: Int64

    enum CodingKeys: String, CodingKey { case v, person, name, version, cards, updatedAt = "updated_at" }

    public init(person: String, name: String, version: String, cards: Int, updatedAt: Int64) {
        v = Self.currentVersion; self.person = TeamCard.keyPart(person); self.name = name; self.version = version
        self.cards = cards; self.updatedAt = updatedAt
    }

    public var key: String { TeamKeys.presence(person) }

    /// Republiée toutes les 6 h (le seau efface au bout de 72 h), au changement de nom ou de version, et quand le
    /// nombre de cartes change, au plus une fois par demi-heure.
    public static let refreshMs: Int64 = 6 * 3_600_000
    public static let cardsChangeMs: Int64 = 30 * 60_000

    /// Empreinte sans la date ni le nombre de cartes.
    public var identityHash: String {
        SHA256.hash(data: Data("\(v)|\(person)|\(name)|\(version)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func shouldPublish(_ p: TeamPresence, published: (hash: String, cards: Int, at: Int64)?, now: Int64) -> Bool {
        guard let pub = published else { return true }
        if pub.hash != p.identityHash || now - pub.at >= refreshMs { return true }
        return pub.cards != p.cards && now - pub.at >= cardsChangeMs
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    public static func decode(_ data: Data) -> TeamPresence? {
        guard let p = try? JSONDecoder().decode(TeamPresence.self, from: data), p.v == currentVersion, !p.person.isEmpty else { return nil }
        return p
    }
}

/// Un membre tel que l'app le montre : nom, vu il y a, cartes en cours.
public struct TeamMember: Codable, Sendable, Equatable, Identifiable {
    public var id: String { person }
    public var person: String
    public var name: String
    /// Dernière trace (présence ou carte), arrondie aux cinq minutes : l'état présent, pas un relevé d'heures.
    public var lastSeen: Int64?
    public var cards: Int
    public var version: String?
    public var me: Bool

    enum CodingKeys: String, CodingKey { case person, name, cards, version, me, lastSeen = "last_seen" }

    public init(person: String, name: String, lastSeen: Int64?, cards: Int, version: String?, me: Bool) {
        self.person = person; self.name = name; self.lastSeen = lastSeen; self.cards = cards; self.version = version; self.me = me
    }

    /// Membres d'après les clés du seau : ceux qui ont une présence, plus ceux qui publient des cartes sans présence
    /// (une version de l'app d'avant les espaces). Le nombre de cartes vient des clés, la dernière trace de la
    /// présence et des cartes connues. Soi d'abord, puis par nom.
    public static func list(keys: [String], presence: [TeamPresence], cards: [TeamCard], me: String) -> [TeamMember] {
        let meKey = TeamCard.keyPart(me)
        var counts: [String: Int] = [:]
        for k in keys { if let o = TeamKeys.cardOwner(k) { counts[o, default: 0] += 1 } }
        var seen: [String: Int64] = [:], names: [String: String] = [:]
        for c in cards {
            seen[c.person] = max(seen[c.person] ?? 0, c.updatedAt)
            if names[c.person] == nil, !c.name.isEmpty { names[c.person] = c.name }
        }
        var out: [String: TeamMember] = [:]
        for p in presence {
            let last = max(p.updatedAt, seen[p.person] ?? 0)
            out[p.person] = TeamMember(person: p.person, name: p.name.isEmpty ? p.person : p.name, lastSeen: round5(last),
                                       cards: counts[p.person] ?? 0, version: p.version, me: p.person == meKey)
        }
        for (person, n) in counts where out[person] == nil {
            out[person] = TeamMember(person: person, name: names[person] ?? person, lastSeen: seen[person].map(round5),
                                     cards: n, version: nil, me: person == meKey)
        }
        return out.values.sorted { ($0.me ? 0 : 1, $0.name.lowercased()) < ($1.me ? 0 : 1, $1.name.lowercased()) }
    }

    static func round5(_ ms: Int64) -> Int64 { ms - ms % 300_000 }
}

/// L'espace tel que l'app et `agco team espace` le montrent (méthode `team.space` du démon).
public struct TeamSpaceView: Codable, Sendable, Equatable {
    /// `sans_bus`, `seau_absent`, `sans_espace`, `illisible`, `pret`, `injoignable`.
    public var state: String
    public var detail: String?
    public var bus: String?
    public var bucket: String
    public var identity: String?
    public var space: TeamSpace?
    public var revision: UInt64?
    public var writtenAt: Int64?
    public var members: [TeamMember]
    public var me: Me

    public struct Me: Codable, Sendable, Equatable {
        public var enabled: Bool
        public var name: String
        /// État de la publication (`desactive`, `sans_bus`, `seau_absent`, `injoignable`, `actif`).
        public var status: String
        public var published: Int
        /// Ajouts de ce Mac (`team.repos`).
        public var localRules: [String]
        /// Règles suivies en tout : celles de l'espace que ce Mac suit, plus les ajouts.
        public var rules: [String]
        /// Règles de l'espace que ce Mac ne suit pas encore : ajoutées par un autre, elles attendent un accord ici.
        public var pendingRules: [String]?

        enum CodingKeys: String, CodingKey {
            case enabled, name, status, published, rules, localRules = "local_rules", pendingRules = "pending_rules"
        }

        public init(enabled: Bool, name: String, status: String, published: Int, localRules: [String], rules: [String]) {
            self.enabled = enabled; self.name = name; self.status = status; self.published = published
            self.localRules = localRules; self.rules = rules
        }
    }

    enum CodingKeys: String, CodingKey {
        case state, detail, bus, bucket, identity, space, revision, members, me, writtenAt = "written_at"
    }

    public init(state: String, bucket: String, me: Me) {
        self.state = state; self.bucket = bucket; self.me = me; members = []
    }

    /// Nom affiché d'une identité, d'après les membres (sinon l'identité elle-même).
    public func displayName(_ identity: String) -> String {
        members.first { $0.person == TeamCard.keyPart(identity) }?.name ?? identity
    }
}

/// Entrée d'un seau : valeur exacte, révision (séquence du flux) et date d'écriture, d'où part l'âge maximal.
public struct TeamKVEntry: Sendable, Equatable {
    public var key: String
    public var value: Data
    public var revision: UInt64
    public var writtenAt: Int64
    public init(key: String, value: Data, revision: UInt64, writtenAt: Int64) {
        self.key = key; self.value = value; self.revision = revision; self.writtenAt = writtenAt
    }
}

public enum TeamKVError: Error, Equatable, CustomStringConvertible {
    /// Écriture conditionnelle refusée : la clé existe déjà (création) ou a changé depuis la révision lue (mise à jour).
    case conflict(String)
    public var description: String {
        switch self { case .conflict(let k): return "\(k) a changé entre la lecture et l'écriture" }
    }
}

/// Ce dont l'entretien de l'espace a besoin d'un seau ; `TeamKV` (client `nats`) l'implémente, les tests le simulent.
public protocol TeamKVStore {
    /// Dernière valeur d'une clé, nil si elle est absente, expirée ou supprimée.
    func entry(_ key: String) throws -> TeamKVEntry?
    /// Écrit seulement si la clé n'existe pas ; `TeamKVError.conflict` sinon.
    func create(_ key: String, _ value: Data) throws
    /// Écrit seulement si la dernière révision est encore `revision` ; `TeamKVError.conflict` sinon.
    func update(_ key: String, _ value: Data, revision: UInt64) throws
    /// Ce Mac a-t-il le droit d'écrire la description `_espace` ? Sur une équipe de l'espace, seul un admin.
    var writesSpace: Bool { get }
}

public extension TeamKVStore {
    var writesSpace: Bool { true }
}

/// Entretien de `_espace` par chaque membre actif, au passage de lecture du démon (toutes les deux minutes).
///
/// Le seau efface toute entrée au bout de 72 h, la description comprise. Quand elle a plus de 24 h, un membre
/// la réécrit à l'identique, octet pour octet, par une écriture conditionnelle sur la révision lue : si un autre
/// membre l'a modifiée (ou déjà rafraîchie) entre-temps, l'écriture est refusée et la version du seau reste.
/// Un membre en retard ne peut donc jamais défaire une modification.
///
/// Si elle a disparu (personne en ligne pendant 72 h), le premier membre qui repasse la recrée depuis sa copie
/// locale, par une création conditionnelle : un seul y arrive. Si la copie recréée était plus ancienne que celle
/// d'un autre membre (même espace, édition inférieure), celui-ci remet la sienne, toujours par écriture conditionnelle.
public enum TeamSpaceKeeper {
    public static let refreshAfterMs: Int64 = 24 * 3_600_000

    public enum Action: String, Sendable, Equatable {
        /// Rien à faire, ou rien dans le seau ni en copie locale.
        case none
        /// Réécrite à l'identique (plus de 24 h).
        case refreshed
        /// Recréée depuis la copie locale (elle avait expiré).
        case recreated
        /// Remplacée par la copie locale, une édition plus récente du même espace.
        case restored
        /// Un autre membre a écrit le premier : sa version est gardée.
        case lostRace
    }

    public struct Outcome: Sendable, Equatable {
        /// Dernière entrée connue du seau après l'entretien.
        public var entry: TeamKVEntry?
        public var space: TeamSpace?
        public var action: Action
    }

    public static func maintain(_ store: TeamKVStore, cached: Data?, now: Int64) throws -> Outcome {
        let key = TeamKeys.space
        // Sans le droit de l'écrire, ce Mac la lit seulement : ceux qui l'ont l'entretiennent.
        guard store.writesSpace else {
            let e = try store.entry(key)
            return Outcome(entry: e, space: e.flatMap { TeamSpace.decode($0.value) }, action: .none)
        }
        let local = cached.flatMap(TeamSpace.decode)
        if let e = try store.entry(key) {
            let remote = TeamSpace.decode(e.value)
            if let local, let remote, local.sameSpace(remote), local.edition > remote.edition, let cached {
                return try write(store, cached, revision: e.revision, action: .restored)
            }
            if now - e.writtenAt >= refreshAfterMs {
                return try write(store, e.value, revision: e.revision, action: .refreshed)
            }
            return Outcome(entry: e, space: remote, action: .none)
        }
        guard let cached, local != nil else { return Outcome(entry: nil, space: nil, action: .none) }
        do {
            try store.create(key, cached)
        } catch TeamKVError.conflict {
            return try reread(store, action: .lostRace)
        }
        return try reread(store, action: .recreated)
    }

    static func write(_ store: TeamKVStore, _ value: Data, revision: UInt64, action: Action) throws -> Outcome {
        do {
            try store.update(TeamKeys.space, value, revision: revision)
        } catch TeamKVError.conflict {
            return try reread(store, action: .lostRace)
        }
        return try reread(store, action: action)
    }

    static func reread(_ store: TeamKVStore, action: Action) throws -> Outcome {
        let e = try store.entry(TeamKeys.space)
        return Outcome(entry: e, space: e.flatMap { TeamSpace.decode($0.value) }, action: action)
    }
}

/// Copie locale de la description, par bus et par seau (réglage `team.space.cache`) : c'est d'elle que la
/// description est recréée si elle a expiré du seau, et d'elle que viennent les règles tant que le bus ne répond pas.
/// Jamais reprise sur un autre bus ou un autre seau.
public struct TeamSpaceCache: Codable, Sendable, Equatable {
    public static let settingKey = "team.space.cache"
    public var bus: String
    public var bucket: String
    /// Valeur exacte, telle que lue dans le seau.
    public var value: String
    public var revision: UInt64

    public init(bus: String, bucket: String, value: String, revision: UInt64) {
        self.bus = bus; self.bucket = bucket; self.value = value; self.revision = revision
    }

    public var space: TeamSpace? { TeamSpace.decode(Data(value.utf8)) }

    public static func load(_ db: Database, bus: String, bucket: String) throws -> TeamSpaceCache? {
        guard let raw = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [settingKey]),
              let c = try? JSONDecoder().decode(TeamSpaceCache.self, from: Data(raw.utf8)), c.bus == bus, c.bucket == bucket else { return nil }
        return c
    }

    public func save(_ db: Database) throws {
        let data = try JSONEncoder().encode(self)
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [Self.settingKey, String(decoding: data, as: UTF8.self)])
    }
}

/// Règles de l'espace que ce Mac a accepté de suivre (réglage `team.space.accepted`), par bus et par seau.
///
/// Sur un bus d'équipe en clair, quiconque écrit dans le seau peut changer `_espace`. Les règles qu'un autre y ajoute
/// ne sont donc pas suivies d'office : sans cela, un collègue ferait publier à ce Mac les cartes de dépôts hors de
/// l'équipe. Ce Mac suit celles de l'espace tel qu'il l'a rejoint, créé ou modifié lui-même, et celles acceptées
/// depuis dans les réglages. Sur une équipe de l'espace, la description n'est lue que signée par un admin : elle
/// est suivie telle quelle, et ce réglage ne sert pas.
public struct TeamSpaceAccepted: Codable, Sendable, Equatable {
    public static let settingKey = "team.space.accepted"
    public var bus: String
    public var bucket: String
    public var rules: [String]

    public init(bus: String, bucket: String, rules: [String]) {
        self.bus = bus; self.bucket = bucket; self.rules = rules
    }

    public static func load(_ db: Database, bus: String, bucket: String) throws -> TeamSpaceAccepted? {
        guard let raw = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [settingKey]),
              let a = try? JSONDecoder().decode(TeamSpaceAccepted.self, from: Data(raw.utf8)), a.bus == bus, a.bucket == bucket else { return nil }
        return a
    }

    public func save(_ db: Database) throws {
        let data = try JSONEncoder().encode(self)
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [Self.settingKey, String(decoding: data, as: UTF8.self)])
    }

    /// Partage les règles de l'espace entre celles que ce Mac suit et celles qui attendent son accord. Une règle est
    /// suivie si elle a été acceptée, ou si une règle acceptée plus large la couvre : resserrer n'élargit rien.
    public static func split(_ space: [String], accepted: [String]) -> (followed: [String], pending: [String]) {
        var followed: [String] = [], pending: [String] = []
        for r in space {
            if accepted.contains(where: { TeamRules.matches(r, rule: $0) }) { followed.append(r) } else { pending.append(r) }
        }
        return (followed, pending)
    }
}

/// Résultat de « Vérifier l'accès » : écriture, relecture et purge d'une clé d'essai, plus la configuration du seau.
public struct TeamAccessCheck: Codable, Sendable, Equatable {
    public var write: Bool
    public var read: Bool
    public var cleaned: Bool
    /// Aller-retour écriture puis relecture, en millisecondes.
    public var latencyMs: Int?
    public var error: String?
    public var ttlHours: Double?
    public var history: Int?

    enum CodingKeys: String, CodingKey {
        case write, read, cleaned, error, history
        case latencyMs = "latency_ms", ttlHours = "ttl_hours"
    }

    public init(write: Bool, read: Bool, cleaned: Bool, latencyMs: Int?, error: String?, ttlHours: Double?, history: Int?) {
        self.write = write; self.read = read; self.cleaned = cleaned; self.latencyMs = latencyMs; self.error = error
        self.ttlHours = ttlHours; self.history = history
    }

    public var ok: Bool { write && read && error == nil }
}
