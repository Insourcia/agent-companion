import AgtCore
import Foundation

/// A bus read by the daemon (spec §8): a `config` from `~/.agent-bus/buses/<nom>/`, or the app's local bus.
public struct BusConfig: Sendable, Equatable {
    /// Folder name (`equipe`, `local`): it is the `bus_id` key of the tables.
    public var name: String
    /// Identity of this machine on the bus (`BUS_ID`).
    public var identity: String
    public var url: String
    public var stream: String
    public var marker: String
    /// Bus folder (`inbox.log`, `sent.log`, `threads/`).
    public var dir: URL
    /// Root passed to the team scripts through `AGENT_BUS_HOME`.
    public var home: URL
    public var local: Bool
    /// Space team carried by this bus: encrypted messages on the `MESSAGES` stream, encrypted cards in the
    /// `cartes` bucket, without the `~/.agent-bus` scripts.
    public var space: SpaceLink?
    /// Peer-to-peer team carried by this bus: the same sealed messages as a space team, carried by the node
    /// (`agco-node`, send queue) instead of NATS.
    public var peer: PeerLink?

    public init(name: String, identity: String, url: String, stream: String, marker: String, dir: URL, home: URL, local: Bool,
                space: SpaceLink? = nil, peer: PeerLink? = nil) {
        self.name = name; self.identity = identity; self.url = url; self.stream = stream
        self.marker = marker; self.dir = dir; self.home = home; self.local = local; self.space = space; self.peer = peer
    }

    /// Encrypted team bus (space or peer to peer): signed senders, delivered into sessions by the daemon rather than
    /// by the old bus's scripts.
    public var isTeamChannel: Bool { space != nil || peer != nil }

    /// `nats` client connection: the server, plus the identity of the team account for the space.
    public var conn: NatsConn { space?.conn ?? .server(url) }
    /// Subjects read from the stream.
    public var subjects: String { space == nil ? "agents.>" : "msg.>" }
    /// Displayed name: the team's for the space, the folder's otherwise.
    public var label: String {
        if let p = peer { return L(format: "%@ (peer to peer)", p.teamName) }
        return space.map { L(format: "%@ (space)", $0.teamName) } ?? name
    }

    /// Bus name of a space team: `bus_id` key of the tables, stable as long as the team exists.
    public static func spaceName(team: String) -> String { "espace-\(team)" }
}

/// Peer-to-peer team behind a bus.
public struct PeerLink: Sendable, Equatable {
    public var team: String
    public var teamName: String

    public init(team: String, teamName: String) { self.team = team; self.teamName = teamName }
}

extension BusConfig {
    /// Bus name of a peer-to-peer team (`bus_id` key of the tables), and the stream name its messages are numbered in.
    public static func peerName(team: String) -> String { "peer-\(team)" }
    public static let peerStream = "P2P"
}

/// Space team behind a bus.
public struct SpaceLink: Sendable, Equatable {
    public var server: String
    public var team: String
    public var teamName: String
    /// `Space.natsConn`: server, sentinel and device token for the team's NATS account.
    public var conn: NatsConn

    public init(server: String, team: String, teamName: String, conn: NatsConn) {
        self.server = server; self.team = team; self.teamName = teamName; self.conn = conn
    }
}

extension BusConfig {

    /// Reads `KEY="valeur"` line by line, without executing the file (it is meant to be sourced by bash).
    public static func parseAssignments(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "="), line.first != "." else { continue }
            let key = String(line[..<eq])
            guard key.range(of: "^[A-Z_][A-Z0-9_]*$", options: .regularExpression) != nil else { continue }
            var v = String(line[line.index(after: eq)...])
            if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]) }
            v = v.trimmingCharacters(in: .whitespaces)
            if v.count >= 2, let f = v.first, f == "\"" || f == "'", v.last == f { v = String(v.dropFirst().dropLast()) }
            out[key] = v
        }
        return out
    }

    /// Buses declared under `home/buses/*/config`. Defaults identical to `agent-bus-common.sh`.
    public static func discover(home: URL, fallbackIdentity: String) -> [BusConfig] {
        let buses = home.appendingPathComponent("buses", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: buses.path))?.sorted() ?? []
        return names.compactMap { name in
            let dir = buses.appendingPathComponent(name, isDirectory: true)
            guard let text = try? String(contentsOf: dir.appendingPathComponent("config"), encoding: .utf8) else { return nil }
            let kv = parseAssignments(text)
            guard let url = kv["BUS_URL"], !url.isEmpty else { return nil }
            let id = kv["BUS_ID"].flatMap { $0.isEmpty ? nil : $0 } ?? fallbackIdentity
            return BusConfig(name: name, identity: id, url: url, stream: kv["STREAM"] ?? "AGENTS",
                             marker: kv["BUS_MARKER"] ?? ".insourcia-shared", dir: dir, home: home, local: false)
        }
    }
}

/// Message body as written by `agent-bus-say.sh`:
/// `AAAA-MM-JJ[ HH:MM] nom@dépôt#session>destinataire[ [portée]]: texte`.
public struct BusEnvelope: Sendable, Equatable {
    public var date: String
    public var time: String?
    public var sender: String
    public var recipient: String
    public var scope: String?
    public var text: String

    /// Sender's bare name (`victor` in `victor@data#300852b3`).
    public var senderName: String { String(sender.prefix { $0 != "@" && $0 != "#" }) }
    /// Repo the message was sent from.
    public var senderRepo: String? {
        guard let at = sender.firstIndex(of: "@") else { return nil }
        let rest = sender[sender.index(after: at)...]
        let repo = String(rest.prefix { $0 != "#" })
        return repo.isEmpty ? nil : repo
    }
    /// First eight characters of the sending session: it is the thread identifier on the scripts' side.
    public var senderTag: String? {
        guard let h = sender.lastIndex(of: "#") else { return nil }
        let t = String(sender[sender.index(after: h)...])
        return t.isEmpty ? nil : t
    }

    nonisolated(unsafe) private static let re = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2})(?: (\d{2}:\d{2}))? ([^>\s-][^>\s]*)>([^\s:\[]+)(?: \[([A-Za-z0-9_.-]+)\])?: (.*)$"#,
        options: [.dotMatchesLineSeparators])

    public static func parse(_ s: String) -> BusEnvelope? {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func g(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
        return BusEnvelope(date: g(1)!, time: g(2), sender: g(3)!, recipient: g(4)!, scope: g(5), text: g(6) ?? "")
    }

    /// Does a line of `inbox.log` or `sent.log` start a message?
    public static func startsMessage(_ line: Substring) -> Bool {
        line.range(of: #"^\d{4}-\d{2}-\d{2}( \d{2}:\d{2})? [^>\s-][^>\s]*>[^\s:\[]+( \[[A-Za-z0-9_.-]+\])?: "#, options: .regularExpression) != nil
    }

    /// Kind of a message for the Threads view: dropped file, broadcast information, or addressed request.
    public var kind: String {
        if text.hasPrefix("fichier déposé") { return "fichier" }
        return recipient == "all" ? "info" : "demande"
    }
}

/// Message received from the stream: `nats sub --stream` header then data (one base64 line thanks to `--translate`).
public struct StreamMessage: Sendable, Equatable {
    public var stream: String
    public var seq: Int64
    public var subject: String
    public var ts: Int64
    public var data: String
}

/// Reads the output of `nats sub --stream S --translate base64` line by line.
/// From 1000 on, `nats` writes sequences with a thousands separator (`seq: 1,000`).
public struct SubOutputParser {
    nonisolated(unsafe) private static let header = try! NSRegularExpression(
        pattern: #"^\[#\d+\] Received JetStream message: stream: (\S+) seq: ([\d,]+) / pending: [\d,]+ / subject: (\S+) / time: (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})"#)
    private var pending: (String, Int64, String, Int64)?
    public private(set) var subscribed = false

    public init() {}

    static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    public mutating func feed(_ line: String) -> StreamMessage? {
        if line.contains("Subscribing to subject") { subscribed = true; return nil }
        let ns = line as NSString
        if let m = Self.header.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
            let ts = Self.timeFormat.date(from: ns.substring(with: m.range(at: 4))).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
            pending = (ns.substring(with: m.range(at: 1)), Int64(ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ",", with: "")) ?? 0, ns.substring(with: m.range(at: 3)), ts)
            return nil
        }
        guard let p = pending else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let d = Data(base64Encoded: trimmed), let s = String(data: d, encoding: .utf8) else { return nil }
        pending = nil
        return StreamMessage(stream: p.0, seq: p.1, subject: p.2, ts: p.3, data: s.hasSuffix("\n") ? String(s.dropLast()) : s)
    }
}

/// Messages from `inbox.log` / `sent.log`, for cold start when NATS is unreachable.
/// A line that does not start a message continues the previous one (multi-line message).
public enum BusLogReader {
    public static func read(_ url: URL) -> [(line: Int, env: BusEnvelope)] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out: [(Int, BusEnvelope)] = []
        var current: (Int, [Substring])?
        func flush() {
            if let (n, lines) = current, let e = BusEnvelope.parse(lines.joined(separator: "\n")) { out.append((n, e)) }
        }
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if BusEnvelope.startsMessage(line) {
                flush()
                current = (i + 1, [line])
            } else if current != nil {
                current!.1.append(line)
            }
        }
        flush()
        return out.map { (line: $0.0, env: trimTrailing($0.1)) }
    }

    static func trimTrailing(_ e: BusEnvelope) -> BusEnvelope {
        var e = e
        while e.text.hasSuffix("\n") { e.text.removeLast() }
        return e
    }

    /// Timestamp of a log line: date and time if present, otherwise midnight (local time).
    public static func timestamp(_ e: BusEnvelope) -> Int64 {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = e.time == nil ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm"
        return f.date(from: e.time.map { "\(e.date) \($0)" } ?? e.date).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
    }
}
