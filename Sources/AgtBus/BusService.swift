import AgtCore
import Foundation
import GRDB

/// Daemon bus module (spec §8): one `nats sub --stream` reader per active bus, the local bus
/// (`nats-server -js` on 127.0.0.1), sending through the team scripts.
///
/// Safeguard: a team bus found in `~/.agent-bus` is only read once enabled in the app
/// (`bus.enabled`), never by default.
public final class BusService: @unchecked Sendable {
    public struct State: Sendable {
        public var bus: String
        public var local: Bool
        public var enabled: Bool
        /// `connecte`, `injoignable`, `arrete`.
        public var status: String
        public var detail: String?
        public var url: String
        public var identity: String
    }

    let db: DatabasePool
    let supportDir: URL
    public let natsPath: String
    public let natsServerPath: String
    /// Root of team buses (`AGENT_BUS_HOME`, `~/.agent-bus` by default).
    public let teamHome: URL
    public var onChange: ([String]) -> Void = { _ in }
    /// New message addressed to this machine, arrived live (not during catch-up), with its time in the stream (ms).
    /// Received message: bus, thread, envelope, send date, and its `<bus>/<flux>/<séquence>` reference (`room_inbox.ref`).
    public var onIncoming: (BusConfig, String, BusEnvelope, Int64, String) -> Void = { _, _, _, _, _ in }
    public var enabledBuses: () -> Set<String> = { [] }
    public var localEnabled: () -> Bool = { false }
    public var localPort: () -> Int = { 4250 }
    /// Space teams seen as buses (`BusConfig.space`), and their encrypted channel.
    public var spaceConfigs: () -> [BusConfig] = { [] }
    public var spaceChannel: (BusConfig) -> SpaceChannel? = { _ in nil }
    /// Space teams whose bus the user turned off (active otherwise: joining them counts as consent).
    public var spaceOff: () -> Set<String> = { [] }
    /// Peer-to-peer teams seen as buses (`BusConfig.peer`), their encrypted channel, and the transport: the node's
    /// send queue. `peerState` gives the bus state (node running or not).
    public var peerConfigs: () -> [BusConfig] = { [] }
    public var peerChannel: (BusConfig) -> SpaceChannel? = { _ in nil }
    public var peerSend: (BusConfig, PeerBusMessage, [RegistryDevice]) throws -> PeerSendStatus = { _, _, _ in
        throw AgtError.refused(L("peer to peer unavailable"))
    }
    public var peerState: (BusConfig) -> (status: String, detail: String?) = { _ in ("arrete", nil) }

    /// What the node did with a message right away: recipients' Macs that already have it, those it keeps it for,
    /// and among those, the ones an attempt made since the send failed to reach (`reason`: the node's error).
    /// A pending Mac that is not unreachable is still being delivered to: its receipt is simply late.
    public struct PeerSendStatus: Sendable, Equatable {
        public var delivered: [RegistryDevice]
        public var pending: [RegistryDevice]
        public var unreachable: [RegistryDevice]
        public var reason: String?
        public init(delivered: [RegistryDevice], pending: [RegistryDevice], unreachable: [RegistryDevice] = [], reason: String? = nil) {
            self.delivered = delivered; self.pending = pending; self.unreachable = unreachable; self.reason = reason
        }
    }

    let q = DispatchQueue(label: "agco.bus")
    private var readers: [String: BusReader] = [:]
    private var states: [String: State] = [:]
    private var server: Process?
    private var timer: DispatchSourceTimer?
    private let startedAt = nowMs()
    private var spaceNames: [String] = []
    /// Thread designated by the app when sending, until the message comes back through the stream: the bus format does
    /// not carry the thread. Key: bus, recipient, tag of the sending session.
    private var threadHints: [String: (thread: String, at: Int64)] = [:]
    private let hintsLock = NSLock()

    private static func hintKey(_ bus: String, to: String, tag: String?) -> String { "\(bus)|\(to)|\(tag ?? "")" }

    private func noteHint(_ bus: String, to: String, session: (id: String, cwd: String)?, thread: String?) {
        guard let thread, !thread.isEmpty, to != "all" else { return }
        hintsLock.withLock { threadHints[Self.hintKey(bus, to: to, tag: session.map { String($0.id.prefix(8)) })] = (thread, nowMs()) }
    }

    /// The hint is used once, within two minutes.
    private func takeHint(_ bus: String, env: BusEnvelope) -> String? {
        hintsLock.withLock {
            let now = nowMs()
            threadHints = threadHints.filter { now - $0.value.at < 120_000 }
            return threadHints.removeValue(forKey: Self.hintKey(bus, to: env.recipient, tag: env.senderTag))?.thread
        }
    }

    public init(db: DatabasePool, supportDir: URL, helpersDir: URL?, teamHome: URL? = nil) {
        self.db = db
        self.supportDir = supportDir
        let env = ProcessInfo.processInfo.environment
        func helper(_ n: String, systemFirst: Bool = false) -> String {
            let system = ["/opt/homebrew/bin/\(n)", "/usr/local/bin/\(n)"].first { FileManager.default.isExecutableFile(atPath: $0) }
            if systemFirst, let system { return system }
            if let d = helpersDir, FileManager.default.isExecutableFile(atPath: d.appendingPathComponent(n).path) { return d.appendingPathComponent(n).path }
            return system ?? n
        }
        // Client: the system one first. It is the one the team scripts use, and on this Mac only this path reaches the
        // team server through tailmix (a copy of the same binary, or the app's, fails: gap 62).
        natsPath = env["AGT_NATS"] ?? helper("nats", systemFirst: true)
        natsServerPath = env["AGT_NATS_SERVER"] ?? helper("nats-server")
        self.teamHome = teamHome ?? URL(fileURLWithPath: env["AGT_AGENT_BUS_HOME"] ?? (NSHomeDirectory() + "/.agent-bus"), isDirectory: true)
        q.setSpecific(key: Self.queueKey, value: true)
    }

    // MARK: Configuration

    public static var defaultIdentity: String { NSUserName().lowercased() }

    public var localHome: URL { supportDir.appendingPathComponent("bus", isDirectory: true) }

    /// Declared team buses (active or not).
    public func teamConfigs() -> [BusConfig] { BusConfig.discover(home: teamHome, fallbackIdentity: Self.defaultIdentity) }

    /// Local bus config, written on first launch under `bus/buses/local/config` (scripts' format).
    public func localConfig() -> BusConfig {
        let dir = localHome.appendingPathComponent("buses/local", isDirectory: true)
        let url = "nats://127.0.0.1:\(localPort())"
        let cfgFile = dir.appendingPathComponent("config")
        let kv = (try? String(contentsOf: cfgFile, encoding: .utf8)).map(BusConfig.parseAssignments) ?? [:]
        let id = kv["BUS_ID"].flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultIdentity
        if kv["BUS_URL"] != url {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let text = """
            # Bus local d'Agent Companion : écrit par l'app, lu aussi par agent-bus-say.sh (AGENT_BUS_HOME).
            BUS_ID="\(id)"
            BUS_URL="\(url)"
            STREAM="AGENTS"
            BUS_MARKER=""

            """
            try? text.write(to: cfgFile, atomically: true, encoding: .utf8)
        }
        return BusConfig(name: "local", identity: id, url: url, stream: "AGENTS", marker: "", dir: dir, home: localHome, local: true)
    }

    /// Active buses: enabled team buses, space teams not turned off, plus the local bus if it is running.
    public func activeConfigs() -> [BusConfig] {
        let on = enabledBuses(), off = spaceOff()
        return teamConfigs().filter { on.contains($0.name) } + spaceConfigs().filter { !off.contains($0.name) }
            + peerConfigs().filter { !off.contains($0.name) } + (localEnabled() ? [localConfig()] : [])
    }

    public func config(_ name: String) throws -> BusConfig {
        if name == "local" { return localConfig() }
        guard let c = teamConfigs().first(where: { $0.name == name }) ?? spaceConfigs().first(where: { $0.name == name })
                ?? peerConfigs().first(where: { $0.name == name }) else {
            throw AgtError.notFound(L(format: "unknown bus %@", name))
        }
        return c
    }

    public func currentStates() -> [State] {
        q.sync {
            let active = Set(activeConfigs().map(\.name))
            var out: [State] = (teamConfigs() + spaceConfigs()).map { c in
                states[c.name] ?? State(bus: c.name, local: false, enabled: active.contains(c.name), status: "arrete", detail: nil, url: c.url, identity: c.identity)
            }
            out += peerConfigs().map { c in
                let st = peerState(c)
                return State(bus: c.name, local: false, enabled: active.contains(c.name), status: st.status, detail: st.detail, url: c.url, identity: c.identity)
            }
            if localEnabled() {
                let c = localConfig()
                out.append(states["local"] ?? State(bus: "local", local: true, enabled: true, status: "arrete", detail: nil, url: c.url, identity: c.identity))
            }
            return out.map { var s = $0; s.enabled = active.contains(s.bus); return s }
        }
    }

    // MARK: Cycle

    public func start() {
        q.async { self.reconcile() }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { [weak self] in self?.periodic() }
        t.resume()
        timer = t
    }

    /// Daemon shutdown: readers and the local server stop with it (an orphaned nats-server would hold the port).
    public func shutdown() {
        q.sync {
            for r in readers.values { r.stop() }
            readers = [:]
            stopLocalServer()
        }
    }

    /// Settings changed: starts or stops the readers and the local server.
    public func refresh() { q.async { self.reconcile() } }

    private func reconcile() {
        if localEnabled() { startLocalServer() } else { stopLocalServer() }
        let active = activeConfigs()
        let names = Set(active.map(\.name))
        for (name, r) in readers where !names.contains(name) {
            r.stop()
            readers[name] = nil
            states[name] = nil
        }
        spaceNames = spaceConfigs().map(\.name) + peerConfigs().map(\.name)
        for c in active { recountAwaitingOnce(c) }
        // Peer-to-peer teams have no reader: the node hands their messages over (`receivePeer`).
        for c in active where c.peer == nil && (readers[c.name] == nil || readers[c.name]?.cfg != c) {
            // Space team: no reader as long as this Mac cannot read the registry (invitation not yet
            // approved, Mac to confirm); otherwise messages read in the meantime would be lost for this session.
            if c.space != nil {
                do {
                    guard let ch = spaceChannel(c) else { throw AgtError.refused(L("encrypted channel unavailable")) }
                    _ = try ch.snapshot()
                } catch {
                    readers[c.name]?.stop()
                    readers[c.name] = nil
                    states[c.name] = State(bus: c.name, local: false, enabled: true, status: "injoignable",
                                           detail: L(format: "team registry: %@", "\(error)"), url: c.url, identity: c.identity)
                    continue
                }
            }
            readers[c.name]?.stop()
            refileOnce(c)
            let r = BusReader(cfg: c, nats: natsPath, queue: q)
            r.nextSeq = { [weak self, weak r] in
                let db = (try? self?.db.read { try BusStore.nextSeq($0, bus: c) }) ?? nil
                let seen = (r?.lastSeen ?? 0) > 0 ? r!.lastSeen + 1 : nil
                switch (db, seen) {
                case let (a?, b?): return max(a, b)
                case let (a, b): return a ?? b
                }
            }
            r.onMessage = { [weak self] m in self?.receive(c, m) }
            r.onState = { [weak self] st, detail in self?.setState(c, st, detail) }
            readers[c.name] = r
            states[c.name] = State(bus: c.name, local: c.local, enabled: true, status: "arrete", detail: nil, url: c.url, identity: c.identity)
            r.start()
        }
        onChange(["bus_threads"])
    }

    /// Once per bus and per rule: threads from before `bus_threads.awaiting`, or before its last rule change (messages
    /// that call for no reply no longer wait, 2026-12-29), get their count of messages waiting for a reply.
    private func recountAwaitingOnce(_ c: BusConfig) {
        let key = "bus.awaiting.3.\(c.name)"
        guard ((try? db.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM settings WHERE key=?", arguments: [key]) }) ?? nil) != true else { return }
        do {
            let n = try db.write { db -> Int in
                try BusStore.recountAwaiting(db, bus: c)
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, '1') ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [key])
                return try Int.fetchOne(db, sql: "SELECT count(*) FROM bus_threads WHERE bus_id=? AND awaiting>0", arguments: [c.name]) ?? 0
            }
            AgtLog.shared.info("bus \(c.name): \(n) thread(s) waiting for a reply")
            onChange(["bus_threads"])
        } catch {
            AgtLog.shared.error("bus \(c.name): awaiting recount: \(error)")
        }
    }

    /// Messages of the team channels a session just took (`room_inbox` ids acknowledged by its hook), or that went back
    /// to its queue: their threads' count of messages waiting for a reply follows, so the menu bar bubble only shows
    /// what no session picked up.
    public func refreshAwaiting(inboxIDs ids: [Int64]) {
        guard !ids.isEmpty else { return }
        do {
            let changed = try db.write { db -> Int in
                let refs = try String.fetchAll(db, sql: """
                    SELECT ref FROM room_inbox WHERE source='bus' AND ref IS NOT NULL AND id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
                    """, arguments: StatementArguments(ids))
                guard !refs.isEmpty else { return 0 }
                return try activeConfigs().filter(\.isTeamChannel).reduce(0) { try $0 + BusStore.refreshAwaiting(db, bus: $1, refs: refs) }
            }
            if changed > 0 { onChange(["bus_threads"]) }
        } catch {
            AgtLog.shared.error("bus: awaiting refresh after delivery: \(error)")
        }
    }

    /// Once per bus: outgoing messages the old rule had filed in "the last thread with the
    /// correspondent" get back their thread (`BusStore.refilePlan`). Each move is logged.
    private func refileOnce(_ c: BusConfig) {
        guard !c.isTeamChannel else { return }
        let key = "bus.reclassement.1.\(c.name)"
        guard ((try? db.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM settings WHERE key=?", arguments: [key]) }) ?? nil) != true else { return }
        try? BusStore.refreshClaims(db, bus: c)
        let receipts = BusReceipts.read(c)
        do {
            let moved = try db.write { db -> [BusStore.Refile] in
                let moved = try BusStore.refile(db, bus: c, receipts: receipts)
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [key, "\(moved.count)"])
                return moved
            }
            for m in moved {
                AgtLog.shared.info("bus \(c.name) : message \(m.seq) de \(m.sender) remis dans le fil #\(m.to), \(m.why.rawValue) (était dans #\(m.from))")
            }
            if !moved.isEmpty { onChange(["bus_messages", "bus_threads"]) }
        } catch {
            AgtLog.shared.error("bus \(c.name) : reclassement des fils : \(error)")
        }
    }

    private func periodic() {
        // Team joined or left, Mac finally registered: the readers follow.
        if spaceConfigs().map(\.name) + peerConfigs().map(\.name) != spaceNames
            || activeConfigs().contains(where: { $0.space != nil && readers[$0.name] == nil }) {
            reconcile()
        }
        var adopted = 0
        for c in activeConfigs() {
            try? BusStore.refreshClaims(db, bus: c)
            if !c.isTeamChannel { adopted += (try? BusStore.adoptAnswered(db, bus: c, since: nowMs() - 7 * 86_400_000)) ?? 0 }
            watchdog(c)
        }
        onChange(adopted > 0 ? ["bus_messages", "bus_threads"] : ["bus_threads"])
    }

    /// An ephemeral consumer can disappear without `nats sub` noticing (seen at milestone 5):
    /// if the stream has moved beyond what the reader has seen, two readings in a row, the reader is restarted.
    private func watchdog(_ c: BusConfig) {
        guard let r = readers[c.name], r.connected else { return }
        let (st, out) = runNats(c.conn.args + ["stream", "info", c.stream, "--json", "--timeout", "6s"], env: c.conn.env, timeout: 8)
        guard st == 0, let d = out.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let state = o["state"] as? [String: Any], let last = (state["last_seq"] as? NSNumber)?.int64Value else { return }
        let seen = max(r.lastSeen, ((try? db.read { try BusStore.nextSeq($0, bus: c) }) ?? nil).map { $0 - 1 } ?? 0)
        if last > seen {
            r.lagging += 1
            if r.lagging >= 2 {
                AgtLog.shared.info("bus \(c.name) : le lecteur n'a rien vu après la séquence \(seen) (flux à \(last)) : relance")
                r.lagging = 0
                r.restart()
            }
        } else {
            r.lagging = 0
        }
    }

    private func setState(_ c: BusConfig, _ status: String, _ detail: String?) {
        let before = states[c.name]?.status
        states[c.name] = State(bus: c.name, local: c.local, enabled: true, status: status, detail: detail, url: c.url, identity: c.identity)
        if status == "injoignable", before != "injoignable" {
            // Cold start without NATS: reread the scripts' logs, if there is nothing from the stream.
            let n = (try? db.write { db -> Int in
                let hasStream = try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_messages WHERE bus_id=? AND stream=? LIMIT 1", arguments: [c.name, c.stream]) ?? false
                return hasStream ? 0 : try BusStore.importLogs(db, bus: c)
            }) ?? 0
            if n > 0 { AgtLog.shared.info("bus \(c.name) injoignable : \(n) messages relus dans inbox.log et sent.log") }
        }
        if before != status { AgtLog.shared.info("bus \(c.name) : \(status)\(detail.map { " (\($0))" } ?? "")") }
        onChange(["bus_threads"])
    }

    private func receive(_ c: BusConfig, _ m: StreamMessage) {
        let text: String
        if c.space != nil {
            guard let t = openSpaceMessage(c, m) else { return }
            text = t
        } else {
            text = m.data
        }
        store(c, m, text: text, live: m.ts >= startedAt - 120_000)
    }

    /// Files a message read in clear: thread, database, then the follow-ups (notification, delivery into the
    /// session, auto-reply) if it arrived `live`.
    private func store(_ c: BusConfig, _ m: StreamMessage, text: String, live: Bool) {
        guard let env = BusEnvelope.parse(text) else {
            AgtLog.shared.info("bus \(c.name) : message \(m.seq) hors format, ignoré")
            return
        }
        // Message from this machine: its thread depends on what its session holds and has received. Links are reread
        // beforehand (outside the writer), the scripts' reservations too, and the thread designated by the app when sending is reused.
        let outgoing = env.senderName == c.identity && env.recipient != "all"
        var hint: String?
        var receipts = BusReceipts.none
        if outgoing {
            try? BusStore.refreshClaims(db, bus: c)
            hint = takeHint(c.name, env: env)
            if !c.isTeamChannel { receipts = BusReceipts.read(c) }
        }
        var thread: String?
        do {
            thread = try db.write { db -> String? in
                try BusStore.dropLogRows(db, bus: c)
                return try BusStore.insert(db, bus: c, stream: m.stream, seq: m.seq, subject: m.subject, ts: m.ts, env: env,
                                           hint: hint, receipts: receipts)
            }
        } catch {
            AgtLog.shared.error("bus \(c.name) : écriture du message \(m.seq) : \(error)")
        }
        guard let thread else { return }
        onChange(["bus_messages", "bus_threads"])
        // The script links the thread it picked right after publishing: two rereads close together put the
        // message back into that thread if it is not there.
        if outgoing, !c.isTeamChannel, env.senderTag != nil, live {
            for delay in [3.0, 10.0] {
                q.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    let rebound = (try? BusStore.refreshClaims(self.db, bus: c)) ?? false
                    // The thread chosen by the script is no longer tracked: the old bus is abandoned, and its rule (the
                    // last message read) filed an information message in another one's conversation.
                    if rebound { self.onChange(["bus_messages", "bus_threads"]) }
                }
            }
        }
        if env.recipient == c.identity, env.senderName != c.identity, live {
            onIncoming(c, thread, env, m.ts, "\(c.name)/\(m.stream)/\(m.seq)")
        }
    }

    /// Message from a space team: decrypted, and checked against the device that signed it (the sender's name
    /// in the envelope must be that of its account; a broadcast comes from `msg.equipe`, a direct message from
    /// `msg.direct`). nil if it does not concern this Mac or if it is rejected.
    private func openSpaceMessage(_ c: BusConfig, _ m: StreamMessage) -> String? {
        guard let ch = spaceChannel(c) else { return nil }
        do {
            guard let o = try ch.openMessage(Data(m.data.utf8), subject: m.subject) else { return nil }
            if let why = replayRefusal(c, id: o.id, sentAt: o.sentAt, m) {
                AgtLog.shared.info("bus \(c.name) : message \(m.seq) de \(o.author) refusé, \(why)")
                return nil
            }
            let text = o.text, author = o.author
            guard let env = BusEnvelope.parse(text) else { return text }
            guard env.senderName == author, (env.recipient == "all") == (m.subject == SpaceChannel.teamSubject) else {
                AgtLog.shared.info("bus \(c.name) : message \(m.seq) signé par \(author) mais adressé « \(env.sender)>\(env.recipient) » : refusé")
                return nil
            }
            return text
        } catch {
            AgtLog.shared.info("bus \(c.name) : message \(m.seq) illisible : \(error)")
            return nil
        }
    }

    // MARK: Peer to peer

    /// A message the node received from a member of a peer-to-peer team: opened, checked like a space message
    /// (signing device, sender name, broadcast or direct), refused if replayed, then filed under the next number of
    /// the bus's `P2P` stream, dated when this Mac received it. Returns false if it was refused (the caller still
    /// acknowledges it to the node: it will not get any better).
    @discardableResult
    public func receivePeer(bus name: String, message: PeerBusMessage, receivedAt: Int64 = nowMs()) -> Bool {
        // Called from the node's pump, or while sending from a follow-up already running on the bus queue (room,
        // reply): never wait for the queue from within it.
        onQueue {
            guard let c = peerConfigs().first(where: { $0.name == name }), let ch = peerChannel(c) else {
                AgtLog.shared.info("bus \(name) : message pair à pair pour une équipe inconnue, ignoré")
                return false
            }
            do {
                guard let o = try ch.openMessage(Data(message.sealed.utf8), subject: message.subject) else { return false }
                if let why = peerReplayRefusal(c, id: o.id, sentAt: o.sentAt, now: receivedAt) {
                    AgtLog.shared.info("bus \(c.name) : message \(o.id.prefix(8)) de \(o.author) refusé, \(why)")
                    return false
                }
                if let env = BusEnvelope.parse(o.text),
                   env.senderName != o.author || (env.recipient == "all") != (message.subject == SpaceChannel.teamSubject) {
                    AgtLog.shared.info("bus \(c.name) : message signé par \(o.author) mais adressé « \(env.sender)>\(env.recipient) » : refusé")
                    return false
                }
                let seq = ((try? db.read { try BusStore.nextSeq($0, bus: c) }) ?? nil) ?? 1
                let m = StreamMessage(stream: c.stream, seq: seq, subject: message.subject, ts: receivedAt, data: o.text)
                store(c, m, text: o.text, live: true)
                return true
            } catch {
                AgtLog.shared.info("bus \(c.name) : message pair à pair illisible : \(error)")
                return false
            }
        }
    }

    private func peerReplayRefusal(_ c: BusConfig, id: String, sentAt: Int64, now: Int64) -> String? {
        let key = "peer.replay.\(c.name)"
        var g = peerGuards[c.name] ?? {
            let saved = (try? db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }) ?? nil
            return saved.flatMap { try? JSONDecoder().decode(PeerReplayGuard.self, from: Data($0.utf8)) } ?? PeerReplayGuard()
        }()
        let why = g.refusal(id: id, sentAt: sentAt, now: now)
        peerGuards[c.name] = g
        if why == nil, let data = try? JSONEncoder().encode(g) {
            try? db.write {
                try $0.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [key, String(decoding: data, as: UTF8.self)])
            }
        }
        return why
    }

    private var peerGuards: [String: PeerReplayGuard] = [:]
    private static let queueKey = DispatchSpecificKey<Bool>()

    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.queueKey) == true { return body() }
        return q.sync(execute: body)
    }

    /// The encrypted channel of a team bus, space or peer to peer.
    public func teamChannel(_ c: BusConfig) -> SpaceChannel? { c.peer != nil ? peerChannel(c) : spaceChannel(c) }

    /// Peer-to-peer team: sealed like a space message, handed to the node's send queue for each recipient Mac,
    /// then filed here as if it had come back from a stream (it is this Mac's own copy). The node answers within a
    /// few seconds with the Macs it already reached; the others get it when they are back online.
    private func publishToPeer(_ c: BusConfig, to: String, text: String, scope: String?, session: (id: String, cwd: String)?) throws -> SendResult {
        guard let ch = peerChannel(c) else { throw AgtError.refused(L(format: "FAILED: team %@: encrypted channel unavailable. Message NOT sent.", c.label)) }
        let msg = try Self.envelopeText(identity: c.identity, to: to, text: text, scope: scope, session: session)
        let sealed: (subject: String, payload: Data, devices: [RegistryDevice])
        do { sealed = try ch.sealForDevices(msg, to: to) } catch { throw AgtError.refused(L(format: "REFUSED: %@. Nothing was sent.", "\(error)")) }
        let item = PeerBusMessage(subject: sealed.subject, sealed: sealed.payload)
        var status = PeerSendStatus(delivered: [], pending: [])
        if !sealed.devices.isEmpty {
            do { status = try peerSend(c, item, sealed.devices) } catch {
                throw AgtError.refused(L(format: "FAILED: peer-to-peer node (%@). Message NOT sent.", "\(error)"))
            }
        }
        receivePeer(bus: c.name, message: item)
        let snapshot = try? ch.snapshot()
        func who(_ devs: [RegistryDevice]) -> String {
            let names = Set(devs.compactMap { d in snapshot?.handle(of: d.account) }).sorted()
            return names.isEmpty ? L("your other Macs") : names.joined(separator: ", ")
        }
        var lines = [L(format: "sent encrypted to %@ on “%@” (%lld chars)", to, c.label, text.count)]
        if !status.delivered.isEmpty { lines.append(L(format: "delivered to %@", who(status.delivered))) }
        let unreachable = status.pending.filter { status.unreachable.contains($0) }
        let late = status.pending.filter { !status.unreachable.contains($0) }
        if !unreachable.isEmpty {
            lines.append(L(format: "queued for %@: their Mac cannot be reached right now (%@), the message leaves as soon as it is back (agco bus queue)",
                           who(unreachable), status.reason ?? "?"))
        }
        if !late.isEmpty {
            lines.append(L(format: "no receipt yet from %@: delivery is still in progress (agco bus queue)", who(late)))
        }
        return SendResult(output: lines.joined(separator: "\n"), via: "pair-a-pair")
    }

    /// Replay guard for a team, kept across launches in the settings (`space.replay.<bus>`).
    /// Called from the reader's queue, one message at a time.
    private var replayGuards: [String: SpaceReplayGuard] = [:]

    private func replayRefusal(_ c: BusConfig, id: String, sentAt: Int64, _ m: StreamMessage) -> String? {
        let key = "space.replay.\(c.name)"
        var g = replayGuards[c.name] ?? {
            let saved = (try? db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }) ?? nil
            return saved.flatMap { try? JSONDecoder().decode(SpaceReplayGuard.self, from: Data($0.utf8)) } ?? SpaceReplayGuard()
        }()
        let before = g
        let why = g.refusal(id: id, sentAt: sentAt, streamAt: m.ts, seq: m.seq)
        replayGuards[c.name] = g
        if g != before, let data = try? JSONEncoder().encode(g) {
            try? db.write {
                try $0.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [key, String(decoding: data, as: UTF8.self)])
            }
        }
        return why
    }

    // MARK: Bus local

    private func startLocalServer() {
        if let s = server, s.isRunning { return }
        let c = localConfig()
        if pingStream(c) { setState(c, "connecte", nil); return }   // server already there (daemon restarted)
        let store = localHome.appendingPathComponent("js", isDirectory: true)
        try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: natsServerPath)
        p.arguments = ["-js", "-a", "127.0.0.1", "-p", "\(localPort())", "-sd", store.path, "-n", "agent-companion-local"]
        let log = localHome.appendingPathComponent("nats-server.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: log) { h.seekToEndOfFile(); p.standardOutput = h; p.standardError = h }
        do {
            try p.run()
            server = p
            AgtLog.shared.info("bus local : nats-server lancé sur 127.0.0.1:\(localPort()) (pid \(p.processIdentifier))")
        } catch {
            AgtLog.shared.error("bus local : nats-server introuvable ou refusé (\(natsServerPath)) : \(error)")
            return
        }
        for _ in 0..<40 {
            if pingStream(c) { return }
            if ensureStream(c) { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        AgtLog.shared.error("bus local : flux AGENTS non créé")
    }

    private func stopLocalServer() {
        guard let s = server else { return }
        if s.isRunning { s.terminate() }
        server = nil
        AgtLog.shared.info("bus local : nats-server arrêté")
    }

    func runNats(_ args: [String], env: [String: String] = [:], timeout: TimeInterval = 5) -> (Int32, String) {
        NatsCLI.run(natsPath, args, env: env, timeout: timeout)
    }

    private func pingStream(_ c: BusConfig) -> Bool {
        runNats(["--server", c.url, "stream", "info", c.stream, "--json", "--timeout", "2s"], timeout: 4).0 == 0
    }

    private func ensureStream(_ c: BusConfig) -> Bool {
        runNats(["--server", c.url, "stream", "add", c.stream, "--subjects", "agents.>", "--storage", "file",
                 "--retention", "limits", "--max-age", "30d", "--defaults", "--timeout", "2s"], timeout: 5).0 == 0
    }

    // MARK: Envoi

    /// Send script: the one at the bus root, otherwise the one in `~/.agent-bus/hooks` (read, never modified).
    public func script(_ name: String, for c: BusConfig) -> String? {
        let candidates = [c.home.appendingPathComponent("hooks/\(name)").path, teamHome.appendingPathComponent("hooks/\(name)").path]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public struct SendResult: Sendable { public var output: String; public var via: String }

    /// Sends through `agent-bus-say.sh` (or `agent-bus-file.sh put` for a file). The script's rejection is passed up as is.
    /// Without a script, the local bus publishes itself in the same format (4000-character rule included).
    public func send(bus name: String, to: String, text: String, scope: String?, thread: String?, file: String?,
                     session: (id: String, cwd: String)?) throws -> SendResult {
        let c = try config(name)
        // A team member named by the start of their name gets the message under their full name.
        let to = teamChannel(c)?.member(to) ?? to
        if file == nil { noteHint(c.name, to: to, session: session, thread: thread) }
        let text = file == nil ? BusThreads.citingThread(text, thread: thread, to: to, sessionTag: session.map { String($0.id.prefix(8)) }) : text
        if c.peer != nil {
            if file != nil { throw AgtError.refused(L("REFUSED: files and sessions do not go over a peer-to-peer team yet. Nothing was sent.")) }
            return try publishToPeer(c, to: to, text: text, scope: scope, session: session)
        }
        if c.space != nil {
            if let file { return try sendFileToSpace(c, to: to, path: file, note: text, scope: scope, session: session) }
            return try publishToSpace(c, to: to, text: text, scope: scope, session: session)
        }
        let scriptName = file == nil ? "agent-bus-say.sh" : "agent-bus-file.sh"
        guard let sh = script(scriptName, for: c) else {
            guard c.local, file == nil else { throw AgtError.refused(L(format: "%@ not found: neither in %@/hooks nor in %@/hooks", scriptName, c.home.path, teamHome.path)) }
            return try publishNative(c, to: to, text: text, scope: scope, session: session)
        }
        var args = [sh]
        if let file {
            args += ["put", file, "--bus", c.name, "--to", to]
            if let scope, !scope.isEmpty { args += ["--scope", scope] }
            if !text.isEmpty { args += ["--note", text] }
        } else {
            args += ["--bus", c.name]
            if let scope, !scope.isEmpty { args += ["--scope", scope] }
            // A thread opened by a session of this machine does not exist for the scripts: their `--thread` links a
            // session of the correspondent.
            if let thread, !thread.isEmpty, BusThreads.ownTag(thread, remote: to) == nil { args += ["--thread", thread] }
            args += [to, text]
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = args
        let cwd = session?.cwd ?? NSHomeDirectory()
        p.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: cwd) ? cwd : NSHomeDirectory())
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE") && !$0.key.hasPrefix("AGENT_BUS") && !$0.key.hasPrefix("AGT_") }
        env["AGENT_BUS_HOME"] = c.home.path
        let natsDir = (natsPath as NSString).deletingLastPathComponent
        env["PATH"] = [natsDir, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].filter { !$0.isEmpty }.joined(separator: ":")
        if let sid = session?.id { env["CLAUDE_CODE_SESSION_ID"] = sid }
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        try p.run()
        nonisolated(unsafe) var errData = Data()
        let g = DispatchGroup(); g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: killer)
        let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit(); killer.cancel(); g.wait()
        let e = String(decoding: errData, as: UTF8.self)
        let all = [e, o].filter { !$0.isEmpty }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.terminationStatus == 0 else { throw AgtError.refused(all.isEmpty ? L(format: "%@: code %lld", scriptName, Int64(p.terminationStatus)) : all) }
        return SendResult(output: all, via: (sh as NSString).lastPathComponent)
    }

    /// Body in the scripts' format (`AAAA-MM-JJ nom@dépôt#session>destinataire [portée]: texte`), with their rules:
    /// 4000 characters at most, scope in `a-z 0-9 . _ -`.
    static func envelopeText(identity: String, to: String, text: String, scope: String?, session: (id: String, cwd: String)?) throws -> String {
        guard text.count <= 4000 else {
            throw AgtError.refused(L(format: "REFUSED: %lld characters, the maximum is 4000. Nothing was sent.", text.count))
        }
        if let scope, scope.range(of: "^[a-zA-Z0-9_.-]+$", options: .regularExpression) == nil {
            throw AgtError.refused(L(format: "REFUSED: invalid scope “%@” (a-z, 0-9, . _ - only).", scope))
        }
        let repo = session.map { ($0.cwd as NSString).lastPathComponent } ?? ""
        let from = identity + (repo.isEmpty ? "" : "@\(repo.replacingOccurrences(of: " ", with: "_"))") + (session.map { "#\($0.id.prefix(8))" } ?? "")
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"; day.locale = Locale(identifier: "en_US_POSIX")
        return "\(day.string(from: Date())) \(from)>\(to)\(scope.map { $0.isEmpty ? "" : " [\($0)]" } ?? ""): \(text)"
    }

    /// Space team: encrypted for the team (`all`) or for the recipient's Macs and the sender's own, then published
    /// with a JetStream ack (the message is stored in the stream, or the send fails).
    private func publishToSpace(_ c: BusConfig, to: String, text: String, scope: String?, session: (id: String, cwd: String)?) throws -> SendResult {
        guard let ch = spaceChannel(c) else { throw AgtError.refused(L(format: "FAILED: team %@: encrypted channel unavailable. Message NOT sent.", c.label)) }
        let msg = try Self.envelopeText(identity: c.identity, to: to, text: text, scope: scope, session: session)
        let sealed: (subject: String, payload: Data)
        do { sealed = try ch.sealMessage(msg, to: to) } catch { throw AgtError.refused(L(format: "REFUSED: %@. Nothing was sent.", "\(error)")) }
        let (st, out) = runNats(c.conn.args + ["pub", "--jetstream", "--no-templates", sealed.subject, String(decoding: sealed.payload, as: UTF8.self)],
                                env: c.conn.env, timeout: 10)
        guard st == 0 else { throw AgtError.refused(L(format: "FAILED: space unreachable (%@). Message NOT sent.", TeamKV.failure(out))) }
        return SendResult(output: L(format: "sent encrypted to %@ on “%@” (%lld chars)", to, c.label, text.count), via: "espace")
    }

    // MARK: Space transfers

    /// Transfers (sessions, files) of a space team.
    public func spaceSends(bus name: String) throws -> SpaceSends {
        let c = try config(name)
        guard c.space != nil else { throw AgtError.invalid(L(format: "%@ is not a space team", name)) }
        guard let ch = spaceChannel(c) else { throw AgtError.refused(L(format: "team %@: encrypted channel unavailable", c.label)) }
        return SpaceSends(nats: natsPath, conn: c.conn, channel: ch)
    }

    public struct SpaceSendResult: Sendable { public var id: String; public var size: Int; public var output: String }

    /// Stores the transfer, then announces it to the recipient with a message carrying `envoi:<id>`. The announcement only
    /// goes out after a successful upload, and an upload whose announcement fails is removed: never a pointer to nothing,
    /// nor an object nobody will look for.
    public func sendToSpace(bus name: String, content: SendContent, scope: String?, session: (id: String, cwd: String)?) throws -> SpaceSendResult {
        let c = try config(name)
        let sends = try spaceSends(bus: name)
        let (id, size) = try sends.put(content)
        do {
            let r = try publishToSpace(c, to: content.to, text: SpaceSends.announcement(content, id: id, size: size), scope: scope, session: session)
            AgtLog.shared.info("bus \(c.name) : envoi \(id.prefix(8)) (\(content.kind.rawValue), \(size) octets) pour \(content.to)")
            return SpaceSendResult(id: id, size: size, output: r.output)
        } catch {
            try? sends.delete(id)
            throw error
        }
    }

    /// File dropped on a space team: encrypted like a transfer, then announced.
    private func sendFileToSpace(_ c: BusConfig, to: String, path: String, note: String, scope: String?, session: (id: String, cwd: String)?) throws -> SendResult {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw AgtError.refused(L(format: "REFUSED: %@ is not a file. Nothing was sent.", path))
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        guard size <= SpaceSends.maxBytes else {
            throw AgtError.refused(L(format: "REFUSED: %lld MB, the maximum is %lld MB. Nothing was sent.", size >> 20, SpaceSends.maxBytes >> 20))
        }
        let content = SendContent(kind: .file, to: to, name: url.lastPathComponent, note: note.isEmpty ? nil : note, file: try Data(contentsOf: url))
        let r = try sendToSpace(bus: c.name, content: content, scope: scope, session: session)
        return SendResult(output: L(format: "file “%@” dropped encrypted for %@ (%@); %@", url.lastPathComponent, to, SendPointer.format(r.id), r.output), via: "espace")
    }

    private func publishNative(_ c: BusConfig, to: String, text: String, scope: String?, session: (id: String, cwd: String)?) throws -> SendResult {
        let msg = try Self.envelopeText(identity: c.identity, to: to, text: text, scope: scope, session: session)
        let subject = to == "all" ? "agents.broadcast" : "agents.\(c.identity).to.\(to)"
        let (st, out) = runNats(["--server", c.url, "pub", subject, msg], timeout: 10)
        guard st == 0 else { throw AgtError.refused(L(format: "FAILED: bus unreachable (%@). Message NOT sent. %@", c.url, out)) }
        return SendResult(output: L(format: "sent on %@ via “%@” (%lld chars)", subject, c.name, text.count), via: "nats pub")
    }
}

/// A `nats sub --stream` that runs as long as the bus is active, restarted with an increasing delay if it dies.
final class BusReader: @unchecked Sendable {
    let cfg: BusConfig
    let nats: String
    let queue: DispatchQueue
    var nextSeq: () -> Int64? = { nil }
    var onMessage: (StreamMessage) -> Void = { _ in }
    var onState: (String, String?) -> Void = { _, _ in }
    private var process: Process?
    private var stopped = false
    private var backoff: TimeInterval = 2
    /// Last sequence received, relevant or not (the store only keeps what concerns this machine).
    var lastSeen: Int64 = 0
    var connected = false
    var lagging = 0
    private var restarting = false

    init(cfg: BusConfig, nats: String, queue: DispatchQueue) { self.cfg = cfg; self.nats = nats; self.queue = queue }

    func start() {
        guard !stopped else { return }
        var args = cfg.conn.args + ["sub", "--stream", cfg.stream, cfg.subjects, "--translate", "/usr/bin/base64", "--no-ack"]
        if let n = nextSeq() { args += ["--start-sequence", "\(n)"] } else { args += ["--since", "720h"] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nats)
        p.arguments = args
        if let e = cfg.conn.environment() { p.environment = e }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        nonisolated(unsafe) var parser = SubOutputParser()
        nonisolated(unsafe) var buffer = Data()
        nonisolated(unsafe) var errText = ""
        connected = false
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self, !chunk.isEmpty else { return }
            self.queue.async {
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    let m = parser.feed(line)
                    if parser.subscribed, !self.connected {
                        self.connected = true
                        self.backoff = 2
                        self.onState("connecte", nil)
                    }
                    if let m {
                        self.connected = true
                        self.lastSeen = max(self.lastSeen, m.seq)
                        self.onMessage(m)
                    }
                }
            }
        }
        // "Subscribing to subject …" arrives on stderr: it is the sign that the consumer is in place.
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            let text = String(decoding: d, as: UTF8.self)
            errText = String((errText + text).suffix(600))
            if text.contains("Subscribing to subject"), let self {
                self.queue.async {
                    guard !self.connected else { return }
                    self.connected = true
                    self.backoff = 2
                    self.onState("connecte", nil)
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            self.queue.async {
                guard !self.stopped else { return }
                self.connected = false
                if self.restarting {
                    self.restarting = false
                    self.start()
                    return
                }
                let why = errText.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces)
                self.onState("injoignable", why ?? L(format: "nats sub ended (code %lld)", Int64(proc.terminationStatus)))
                let delay = self.backoff
                self.backoff = min(self.backoff * 2, 60)
                self.queue.asyncAfter(deadline: .now() + delay) { self.start() }
            }
        }
        do {
            try p.run()
            process = p
        } catch {
            onState("injoignable", L(format: "nats not found (%@)", nats))
        }
    }

    /// Restart: the `terminationHandler` resumes from the next sequence.
    func restart() {
        restarting = true
        if let p = process, p.isRunning { p.terminate() }
    }

    func stop() {
        stopped = true
        if let p = process, p.isRunning { p.terminate() }
        process = nil
    }
}
