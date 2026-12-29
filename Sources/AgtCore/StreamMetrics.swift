import Foundation

/// Counter for the event stream the daemon pushes to socket subscribers ("coalescing and A/B benches" card).
///
/// It exists to decide on measurements: before building per-entity coalescing and a per-subscriber byte cap
/// (in the manner of T3 Code's `ThreadLiveEventCoalescer` / `LiveStreamBudget`), we count what actually
/// goes out. Three questions: how many `notifyChanged` signals arrive and how many events come out of them
/// (effectiveness of the 250 ms batching already in place), how many bytes go out per subscriber, and how high the
/// write queue of a slow subscriber grows (writing to the socket is blocking: a subscriber that stops reading makes
/// its connection's queue grow).
///
/// Cost: one lock and a few additions per event. Nothing is written to disk; the figures restart from
/// zero at each startup and are read through `daemon.metrics` or in the diagnostics.
public final class StreamMetrics: @unchecked Sendable {
    /// Sliding window, in seconds, for the recent rate.
    public static let window = 60

    private let lock = NSLock()
    private let clock: () -> Int64
    private let startedAt: Int64

    private var notifyCalls = 0
    private var tablesNotified = 0
    private var events: [String: Int] = [:]
    private var frames = 0
    private var bytes: Int64 = 0
    private var responseFrames = 0
    private var responseBytes: Int64 = 0
    /// Bytes waiting to be written, per connection; only connections with a non-empty queue are listed.
    private var pending: [ObjectIdentifier: Int64] = [:]
    private var pendingHighWater: Int64 = 0
    /// Events emitted per second: `buckets[s % window]` holds the value for second `stamps[s % window]`.
    private var buckets = [Int](repeating: 0, count: StreamMetrics.window)
    private var stamps = [Int64](repeating: -1, count: StreamMetrics.window)
    private var peakPerSecond = 0

    /// `clock` in milliseconds; replaceable for tests.
    public init(clock: @escaping () -> Int64 = { nowMs() }) {
        self.clock = clock
        self.startedAt = clock()
    }

    /// One call to `notifyChanged`, before batching.
    public func notified(tables: Int) {
        lock.lock(); defer { lock.unlock() }
        notifyCalls += 1
        tablesNotified += tables
    }

    /// One event broadcast to `subscribers` subscribers, `size` bytes each.
    public func emitted(_ event: String, size: Int, subscribers: Int) {
        lock.lock(); defer { lock.unlock() }
        events[event, default: 0] += 1
        frames += subscribers
        bytes += Int64(size * subscribers)
        let sec = clock() / 1000
        let i = Int(sec % Int64(Self.window))
        if stamps[i] != sec { stamps[i] = sec; buckets[i] = 0 }
        buckets[i] += 1
        peakPerSecond = max(peakPerSecond, buckets[i])
    }

    /// A response to a request (not an event), to put the event volume in perspective.
    public func responded(size: Int) {
        lock.lock(); defer { lock.unlock() }
        responseFrames += 1
        responseBytes += Int64(size)
    }

    /// Bytes queued for a connection (before the actual write).
    public func enqueued(_ conn: ObjectIdentifier, size: Int) {
        lock.lock(); defer { lock.unlock() }
        let p = pending[conn, default: 0] + Int64(size)
        pending[conn] = p
        pendingHighWater = max(pendingHighWater, p)
    }

    /// Bytes taken off the queue (written, or dropped because the connection is closed).
    public func dequeued(_ conn: ObjectIdentifier, size: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let p = pending[conn] else { return }
        let left = p - Int64(size)
        // An empty queue leaves the table: a late send on a closed connection leaves nothing behind.
        if left > 0 { pending[conn] = left } else { pending.removeValue(forKey: conn) }
    }

    /// Connection closed: its queue no longer counts.
    public func closed(_ conn: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        pending.removeValue(forKey: conn)
    }

    public struct Snapshot: Codable, Sendable, Equatable {
        public var uptime_s: Double
        public var notify_calls: Int
        public var tables_notified: Int
        /// Events emitted, by name (`db.changed`, `task.progress`, `notify`).
        public var events: [String: Int]
        public var events_total: Int
        /// Sends to subscribers (an event counts once per subscriber).
        public var frames: Int
        public var bytes: Int64
        public var response_frames: Int
        public var response_bytes: Int64
        /// Events emitted over the last `window_s` seconds, and the most in one second since startup.
        public var window_s: Int
        public var events_in_window: Int
        public var peak_per_second: Int
        /// Bytes waiting to be written: the longest queue right now, and the longest seen since startup.
        public var pending_bytes_max: Int64
        public var pending_bytes_high_water: Int64
        /// Connections with bytes waiting.
        public var connections_waiting: Int
    }

    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        let sec = now / 1000
        var recent = 0
        for i in 0..<Self.window where stamps[i] > sec - Int64(Self.window) { recent += buckets[i] }
        return Snapshot(uptime_s: Double(now - startedAt) / 1000,
                        notify_calls: notifyCalls, tables_notified: tablesNotified,
                        events: events, events_total: events.values.reduce(0, +),
                        frames: frames, bytes: bytes,
                        response_frames: responseFrames, response_bytes: responseBytes,
                        window_s: Self.window, events_in_window: recent, peak_per_second: peakPerSecond,
                        pending_bytes_max: pending.values.max() ?? 0, pending_bytes_high_water: pendingHighWater,
                        connections_waiting: pending.count)
    }

    /// Diagnostics lines.
    public static func diagnosticLines(_ s: Snapshot) -> [String] {
        let up = max(s.uptime_s, 1)
        let names = s.events.keys.sorted().map { "\($0) \(s.events[$0]!)" }.joined(separator: ", ")
        let ratio = s.events["db.changed"].map { $0 > 0 ? String(format: "%.1f", Double(s.notify_calls) / Double($0)) : "–" } ?? "–"
        return [
            L("## Event stream"),
            L(format: "- %lld events in %lld s (%@/s): %@", s.events_total, Int(s.uptime_s),
              String(format: "%.3f", Double(s.events_total) / up), names.isEmpty ? L("none") : names),
            L(format: "- %lld in the last %lld seconds, at most %lld in one second", s.events_in_window, s.window_s, s.peak_per_second),
            L(format: "- %lld table notifications grouped into %lld db.changed (%@ per 1)", s.notify_calls, s.events["db.changed"] ?? 0, ratio),
            L(format: "- sent to subscribers: %lld frames, %lld bytes; replies: %lld frames, %lld bytes",
              s.frames, s.bytes, s.response_frames, s.response_bytes),
            L(format: "- write queue: %lld bytes pending, at most %lld since startup, %lld connections waiting",
              s.pending_bytes_max, s.pending_bytes_high_water, s.connections_waiting),
        ]
    }
}
