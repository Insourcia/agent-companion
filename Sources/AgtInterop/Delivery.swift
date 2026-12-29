import AgtCore
import Foundation

/// One HTTP request an outbound channel sends.
public struct OutboundRequest: Sendable {
    public var url: URL
    public var headers: [String: String]
    public var body: Data
    public init(url: URL, headers: [String: String], body: Data) { self.url = url; self.headers = headers; self.body = body }
}

public enum OutboundTransportError: Error, Sendable, CustomStringConvertible {
    case network(String)
    public var description: String { if case .network(let m) = self { return m }; return "" }
}

/// Sends one request and returns the HTTP status, or throws on a network error. Must honour `timeout`.
public typealias OutboundTransport = @Sendable (OutboundRequest, _ timeout: TimeInterval) throws -> Int
public typealias DeliveryScheduler = @Sendable (_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> Void

/// HTTP POST through `/usr/bin/curl`, like the rest of the daemon (URLSession cannot reach some hosts from a
/// launchd agent). Redirects are not followed.
public let curlOutboundTransport: OutboundTransport = { req, timeout in
    do {
        return try Curl.request("POST", req.url, headers: req.headers, body: req.body, timeout: timeout).status
    } catch let e as Curl.NetworkError {
        throw OutboundTransportError.network(e.message)
    }
}

public enum DeliveryOutcome: Sendable, Equatable {
    case delivered(Int)
    case retryable(String)
    case refused(String)

    public var message: String {
        switch self {
        case .delivered(let s): "HTTP \(s)"
        case .retryable(let m), .refused(let m): m
        }
    }

    /// 2xx delivered. Network errors, 408, 429 and 5xx are worth another try. Other answers (4xx, redirects) mean
    /// the receiver refused the request: trying again would only repeat the refusal.
    public static func classify(_ result: Result<Int, Error>) -> DeliveryOutcome {
        switch result {
        case .success(let s) where (200..<300).contains(s): return .delivered(s)
        case .success(let s) where s == 408 || s == 429 || s >= 500: return .retryable("HTTP \(s)")
        case .success(let s) where s == 0: return .retryable("no HTTP answer")
        case .success(let s): return .refused("HTTP \(s)")
        case .failure(let e): return .retryable("\(e)")
        }
    }
}

/// State of the last deliveries, for the settings pane and `agco integrations … show`.
public struct DeliveryStatus: Sendable, Equatable {
    public var lastAttemptAt: Date?
    public var lastSuccessAt: Date?
    public var lastHTTPStatus: Int?
    public var lastError: String?
    public var lastEventType: String?
    public var lastEventID: String?
    public var delivered = 0
    public var failed = 0
    public var dropped = 0
    public var queued = 0

    public init() {}

    public var json: JSONValue {
        var o: [String: JSONValue] = ["delivered": .int(Int64(delivered)), "failed": .int(Int64(failed)),
                                      "dropped": .int(Int64(dropped)), "queued": .int(Int64(queued))]
        if let d = lastAttemptAt { o["last_attempt_at"] = .string(AppEvent.timestamp(d)) }
        if let d = lastSuccessAt { o["last_success_at"] = .string(AppEvent.timestamp(d)) }
        if let s = lastHTTPStatus { o["last_http_status"] = .int(Int64(s)) }
        if let e = lastError { o["last_error"] = .string(e) }
        if let t = lastEventType { o["last_event_type"] = .string(t) }
        if let i = lastEventID { o["last_event_id"] = .string(i) }
        return .object(o)
    }
}

/// Ordered delivery with retries, shared by the outbound channels (webhook, ntfy).
///
/// Items go out on a serial queue, one at a time, in order. A retryable failure is tried again after each of
/// `retryDelays`, then given up. At most `queueLimit` items wait; past that the oldest is dropped and counted, so a
/// receiver that is down for hours never grows the daemon's memory.
public final class DeliveryQueue<Item: Sendable>: @unchecked Sendable {
    public var queueLimit: Int
    public var retryDelays: [TimeInterval]

    private let name: String
    private let queue: DispatchQueue
    private let identify: @Sendable (Item) -> (type: String, id: String)
    private let send: @Sendable (Item) -> DeliveryOutcome
    private var scheduler: DeliveryScheduler
    private let lock = NSLock()
    private var pending: [Item] = []
    private var inFlight = false
    private var state = DeliveryStatus()

    /// `send` makes one attempt with the current settings; `identify` names the item in the status and the log.
    public init(name: String, queueLimit: Int, retryDelays: [TimeInterval], scheduler: DeliveryScheduler? = nil,
                identify: @escaping @Sendable (Item) -> (type: String, id: String),
                send: @escaping @Sendable (Item) -> DeliveryOutcome) {
        self.name = name
        self.queueLimit = queueLimit
        self.retryDelays = retryDelays
        self.identify = identify
        self.send = send
        let q = DispatchQueue(label: "agcod.\(name)", qos: .utility)
        self.queue = q
        self.scheduler = scheduler ?? { delay, work in q.asyncAfter(deadline: .now() + delay, execute: work) }
    }

    public var status: DeliveryStatus {
        lock.withLock {
            var s = state
            s.queued = pending.count
            return s
        }
    }

    public func enqueue(_ item: Item) {
        // Queued under the lock, not on the delivery queue: a delivery waiting on a slow receiver must not
        // leave items piling up as pending blocks, outside the bound.
        let start: Bool = lock.withLock {
            pending.append(item)
            if pending.count > queueLimit {
                pending.removeFirst(pending.count - queueLimit)
                state.dropped += 1
            }
            return !inFlight
        }
        if start { queue.async { [self] in pump() } }
    }

    /// One attempt, outside the queue ("Send test"), with `attempt` in place of the usual send when given.
    /// Recorded in the status like any delivery.
    public func sendNow(_ item: Item, attempt: ((Item) -> DeliveryOutcome)? = nil) -> DeliveryOutcome {
        let o = (attempt ?? send)(item)
        record(item, o, final: true)
        return o
    }

    private func pump() {
        let next: Item? = lock.withLock {
            guard !inFlight, !pending.isEmpty else { return nil }
            inFlight = true
            return pending.removeFirst()
        }
        guard let item = next else { return }
        attempt(item, number: 1)
    }

    private func attempt(_ item: Item, number: Int) {
        let outcome = send(item)
        if case .retryable = outcome, number <= retryDelays.count {
            record(item, outcome, final: false)
            let q = queue
            scheduler(retryDelays[number - 1]) { [self] in q.async { self.attempt(item, number: number + 1) } }
            return
        }
        record(item, outcome, final: true)
        lock.withLock { inFlight = false }
        pump()
    }

    private func record(_ item: Item, _ o: DeliveryOutcome, final: Bool) {
        let (type, id) = identify(item)
        lock.withLock {
            state.lastAttemptAt = Date()
            state.lastEventType = type
            state.lastEventID = id
            switch o {
            case .delivered(let s):
                state.lastHTTPStatus = s; state.lastError = nil; state.lastSuccessAt = Date(); state.delivered += 1
            case .retryable(let m), .refused(let m):
                if m.hasPrefix("HTTP "), let s = Int(m.dropFirst(5)) { state.lastHTTPStatus = s } else { state.lastHTTPStatus = nil }
                state.lastError = m
                if final { state.failed += 1 }
            }
        }
        if case .delivered = o { return }
        if final { AgtLog.shared.info("\(name): \(type) \(id) not delivered: \(o.message)") }
    }
}
