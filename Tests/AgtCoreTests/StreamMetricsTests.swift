@testable import AgtCore
import Foundation
import Testing

/// Daemon event stream counter: throughput, coalescing, write queue of a slow subscriber.
@Suite struct StreamMetricsTests {
    final class Clock: @unchecked Sendable {
        var ms: Int64 = 1_000_000
    }

    @Test func countsEventsBytesAndTheCoalescingRatio() {
        let c = Clock()
        let m = StreamMetrics(clock: { c.ms })
        for _ in 0..<6 { m.notified(tables: 2) }
        m.emitted("db.changed", size: 40, subscribers: 2)
        m.emitted("db.changed", size: 50, subscribers: 2)
        m.emitted("notify", size: 100, subscribers: 1)
        m.responded(size: 300)
        c.ms += 10_000
        let s = m.snapshot()
        #expect(s.notify_calls == 6 && s.tables_notified == 12)
        #expect(s.events == ["db.changed": 2, "notify": 1] && s.events_total == 3)
        #expect(s.frames == 5 && s.bytes == 80 + 100 + 100)
        #expect(s.response_frames == 1 && s.response_bytes == 300)
        #expect(s.uptime_s == 10)
        #expect(StreamMetrics.diagnosticLines(s).contains { $0.contains("6 table notifications grouped into 2 db.changed (3.0 per 1)") })
    }

    @Test func theWindowKeepsTheLastMinuteAndThePeakSecond() {
        let c = Clock()
        let m = StreamMetrics(clock: { c.ms })
        for _ in 0..<4 { m.emitted("db.changed", size: 1, subscribers: 1) }
        c.ms += 1_000
        m.emitted("db.changed", size: 1, subscribers: 1)
        #expect(m.snapshot().events_in_window == 5)
        #expect(m.snapshot().peak_per_second == 4)
        // A minute later, the second with 4 events has left the window; the peak stays.
        c.ms += 59_500
        m.emitted("db.changed", size: 1, subscribers: 1)
        let s = m.snapshot()
        #expect(s.events_in_window == 2)
        #expect(s.peak_per_second == 4)
        #expect(s.events_total == 6)
    }

    @Test func aSubscriberThatStopsReadingShowsInThePendingBytes() {
        let m = StreamMetrics()
        // The objects stay alive: two temporaries freed right away could share an address.
        let a = Clock(), b = Clock()
        let slow = ObjectIdentifier(a), fast = ObjectIdentifier(b)
        defer { withExtendedLifetime((a, b)) {} }
        for _ in 0..<10 { m.enqueued(slow, size: 100) }
        m.enqueued(fast, size: 100)
        m.dequeued(fast, size: 100)
        var s = m.snapshot()
        #expect(s.pending_bytes_max == 1000 && s.pending_bytes_high_water == 1000 && s.connections_waiting == 1)
        for _ in 0..<10 { m.dequeued(slow, size: 100) }
        s = m.snapshot()
        #expect(s.pending_bytes_max == 0 && s.pending_bytes_high_water == 1000 && s.connections_waiting == 0)
    }

    @Test func aClosedConnectionLeavesNothingBehind() {
        let m = StreamMetrics()
        let conn = Clock()
        let id = ObjectIdentifier(conn)
        defer { withExtendedLifetime(conn) {} }
        m.enqueued(id, size: 500)
        m.closed(id)
        m.dequeued(id, size: 500)
        #expect(m.snapshot().connections_waiting == 0 && m.snapshot().pending_bytes_max == 0)
    }
}
