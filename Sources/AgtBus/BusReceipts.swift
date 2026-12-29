import AgtCore
import Foundation

/// What the bus scripts know about a message's receipt, read without writing to it. `inbox.log` is the machine's
/// mailbox, not a session's: `claims/<décalage>/sid` names the session that held the message
/// starting at that offset (the drain's reservation), and that file's date says when. `agent-bus-say.sh` uses it
/// to link a thread to the replying session; the app uses it to file an outgoing message in the
/// conversation its session is replying to, instead of guessing "the last thread with this correspondent".
public struct BusReceipts: Sendable {
    public struct Line: Sendable, Equatable {
        /// Date of the line. The mailbox only records the day: it is midnight, unless the line carries a time.
        public var ts: Int64
        /// Correspondent's bare name.
        public var sender: String
        /// Sending session: it is the thread.
        public var thread: String
        /// Session of this machine that held the message, if a reservation exists.
        public var session: String?
        /// Date of that reservation. It is the only precise time in the mailbox.
        public var at: Int64?

        public init(ts: Int64, sender: String, thread: String, session: String?, at: Int64? = nil) {
            self.ts = ts; self.sender = sender; self.thread = thread; self.session = session; self.at = at
        }
    }

    /// Correspondent's message a session held, and since when.
    public struct Received: Sendable, Equatable {
        public var thread: String
        public var at: Int64

        public init(thread: String, at: Int64) { self.thread = thread; self.at = at }
    }

    /// In mailbox order.
    public let lines: [Line]

    public init(lines: [Line]) { self.lines = lines }
    public static let none = BusReceipts(lines: [])

    /// Tolerated drift between the clock of the stream server, which dates messages, and the machine's, which dates
    /// reservations.
    public static let slack: Int64 = 2000

    /// Last message from `from`, in mailbox order, that session `tag` held at `ts`: reserved by
    /// it before that date, or arrived that day at the latest in a thread it holds (`held`). It is the
    /// scripts' `bus_reply_thread` computation, with dates.
    public func lastReceived(from: String, by tag: String, at ts: Int64, held: Set<String> = [],
                             where keep: (Line) -> Bool = { _ in true }) -> Received? {
        let limit = ts > .max - Self.slack ? .max : ts + Self.slack
        for l in lines.reversed() where l.sender == from && keep(l) {
            if l.session?.hasPrefix(tag) == true, (l.at ?? l.ts) <= limit { return Received(thread: l.thread, at: l.at ?? l.ts) }
            if held.contains(l.thread), l.ts <= ts { return Received(thread: l.thread, at: l.ts) }
        }
        return nil
    }

    /// Messages from `from` that session `tag` held after `ts`, in mailbox order.
    public func receivedLater(from: String, by tag: String, after ts: Int64) -> [Received] {
        lines.compactMap { l in
            guard l.sender == from, l.session?.hasPrefix(tag) == true, let at = l.at, at - Self.slack > ts else { return nil }
            return Received(thread: l.thread, at: at)
        }
    }

    /// Date of the oldest reserved message: before it, nothing tells which session received what.
    public var firstReceipt: Int64? { lines.filter { $0.session != nil }.map(\.ts).min() }

    nonisolated(unsafe) private static let head = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2})(?: (\d{2}:\d{2}))? ([^>\s@#]+)(?:@[^#>\s]*)?#([A-Za-z0-9]+)>"#)

    /// Reads a bus's `inbox.log` and reservations. Offsets are the scripts' ones: in bytes, at the start of
    /// the line. Nothing is kept between reads: a reservation taken over by another session changes
    /// hands without any folder date moving.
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
