import AgtCore
import Foundation

/// Ce que les scripts du bus savent de la réception d'un message, lu sans y écrire. `inbox.log` est la boîte du
/// poste, pas celle d'une session : `claims/<décalage>/sid` nomme la session qui a eu en main le message
/// commençant à ce décalage (la réservation du drain), et la date de ce fichier dit quand. `agent-bus-say.sh` s'en
/// sert pour lier un fil à la session qui répond ; l'app s'en sert pour ranger un message sortant dans la
/// conversation à laquelle sa session répond, au lieu de deviner « le dernier fil de ce correspondant ».
public struct BusReceipts: Sendable {
    public struct Line: Sendable, Equatable {
        /// Date de la ligne. La boîte ne note que le jour : c'est minuit, sauf ligne portant une heure.
        public var ts: Int64
        /// Nom seul du correspondant.
        public var sender: String
        /// Session émettrice : c'est le fil.
        public var thread: String
        /// Session de ce poste qui a eu le message en main, si une réservation existe.
        public var session: String?
        /// Date de cette réservation. C'est la seule heure précise de la boîte.
        public var at: Int64?

        public init(ts: Int64, sender: String, thread: String, session: String?, at: Int64? = nil) {
            self.ts = ts; self.sender = sender; self.thread = thread; self.session = session; self.at = at
        }
    }

    /// Message du correspondant qu'une session a eu en main, et depuis quand.
    public struct Received: Sendable, Equatable {
        public var thread: String
        public var at: Int64

        public init(thread: String, at: Int64) { self.thread = thread; self.at = at }
    }

    /// Dans l'ordre de la boîte.
    public let lines: [Line]

    public init(lines: [Line]) { self.lines = lines }
    public static let none = BusReceipts(lines: [])

    /// Écart toléré entre l'horloge du serveur du flux, qui date les messages, et celle du poste, qui date les
    /// réservations.
    public static let slack: Int64 = 2000

    /// Dernier message de `from`, dans l'ordre de la boîte, que la session `tag` avait en main à `ts` : réservé par
    /// elle avant cette date, ou arrivé au plus tard ce jour-là dans un fil qu'elle tient (`held`). C'est le calcul
    /// de `bus_reply_thread` dans les scripts, daté.
    public func lastReceived(from: String, by tag: String, at ts: Int64, held: Set<String> = [],
                             where keep: (Line) -> Bool = { _ in true }) -> Received? {
        let limit = ts > .max - Self.slack ? .max : ts + Self.slack
        for l in lines.reversed() where l.sender == from && keep(l) {
            if l.session?.hasPrefix(tag) == true, (l.at ?? l.ts) <= limit { return Received(thread: l.thread, at: l.at ?? l.ts) }
            if held.contains(l.thread), l.ts <= ts { return Received(thread: l.thread, at: l.ts) }
        }
        return nil
    }

    /// Messages de `from` que la session `tag` a eus en main après `ts`, dans l'ordre de la boîte.
    public func receivedLater(from: String, by tag: String, after ts: Int64) -> [Received] {
        lines.compactMap { l in
            guard l.sender == from, l.session?.hasPrefix(tag) == true, let at = l.at, at - Self.slack > ts else { return nil }
            return Received(thread: l.thread, at: at)
        }
    }

    /// Date du plus ancien message réservé : avant elle, rien ne dit quelle session a reçu quoi.
    public var firstReceipt: Int64? { lines.filter { $0.session != nil }.map(\.ts).min() }

    nonisolated(unsafe) private static let head = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2})(?: (\d{2}:\d{2}))? ([^>\s@#]+)(?:@[^#>\s]*)?#([A-Za-z0-9]+)>"#)

    /// Lit `inbox.log` et les réservations d'un bus. Les décalages sont ceux des scripts : en octets, au début de
    /// la ligne. Rien n'est gardé d'une lecture à l'autre : une réservation reprise par une autre session change
    /// de main sans qu'aucune date de dossier ne bouge.
    public static func read(_ bus: BusConfig) -> BusReceipts {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: bus.dir.appendingPathComponent("inbox.log"), options: .mappedIfSafe), !data.isEmpty else { return .none }
        let claimsDir = bus.dir.appendingPathComponent("claims")
        let claimed = Set(((try? fm.contentsOfDirectory(atPath: claimsDir.path)) ?? []).compactMap { Int($0) })
        func formatter(_ format: String) -> DateFormatter {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = format
            return f
        }
        let day = formatter("yyyy-MM-dd"), minute = formatter("yyyy-MM-dd HH:mm")
        var out: [Line] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let n = raw.count
            var offset = 0
            while offset < n {
                var end = offset
                while end < n, raw[end] != 0x0A { end += 1 }
                if end - offset > 12, (0x30...0x39).contains(raw[offset]) {
                    let s = String(decoding: UnsafeRawBufferPointer(rebasing: raw[offset..<min(end, offset + 400)]), as: UTF8.self)
                    let ns = s as NSString
                    if let m = head.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) {
                        let date = ns.substring(with: m.range(at: 1))
                        let time = m.range(at: 2).location == NSNotFound ? nil : ns.substring(with: m.range(at: 2))
                        let when = time.map { minute.date(from: "\(date) \($0)") } ?? day.date(from: date)
                        var sid: String?, at: Int64?
                        if claimed.contains(offset) {
                            let f = claimsDir.appendingPathComponent("\(offset)/sid")
                            sid = (try? String(contentsOf: f, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                            if sid?.isEmpty == true { sid = nil }
                            if sid != nil {
                                at = ((try? fm.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970 * 1000) }
                            }
                        }
                        out.append(Line(ts: when.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0, sender: ns.substring(with: m.range(at: 3)),
                                        thread: ns.substring(with: m.range(at: 4)), session: sid, at: at))
                    }
                }
                offset = end + 1
            }
        }
        return BusReceipts(lines: out)
    }
}
