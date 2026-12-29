import AgtCore
import Foundation

/// The one place where the daemon publishes `AppEvent`s. Producers call `publish`, which returns at once: the
/// event is handed to subscribers on the hub's own queue, so a slow receiver never holds up the live refresh,
/// the quota poll or the bus.
public final class EventHub: @unchecked Sendable {
    public typealias Subscriber = @Sendable (AppEvent) -> Void

    private let queue = DispatchQueue(label: "agcod.events.hub", qos: .utility)
    private let lock = NSLock()
    private var subscribers: [UUID: Subscriber] = [:]
    private var recentEvents: [AppEvent] = []
    public let recentLimit: Int

    public init(recentLimit: Int = 100) { self.recentLimit = recentLimit }

    @discardableResult
    public func subscribe(_ s: @escaping Subscriber) -> UUID {
        let id = UUID()
        lock.withLock { subscribers[id] = s }
        return id
    }

    public func unsubscribe(_ id: UUID) { _ = lock.withLock { subscribers.removeValue(forKey: id) } }

    public func publish(_ events: [AppEvent]) {
        guard !events.isEmpty else { return }
        let subs: [Subscriber] = lock.withLock {
            recentEvents.append(contentsOf: events)
            if recentEvents.count > recentLimit { recentEvents.removeFirst(recentEvents.count - recentLimit) }
            return Array(subscribers.values)
        }
        queue.async {
            for e in events { for s in subs { s(e) } }
        }
    }

    public func publish(_ e: AppEvent) { publish([e]) }

    /// Last events, oldest first (`events.recent`, `agco events`).
    public func recent(_ patterns: [String] = [], limit: Int? = nil) -> [AppEvent] {
        let all = lock.withLock { recentEvents }.filter { EventPattern.matches($0.type, any: patterns) }
        guard let limit, all.count > limit else { return all }
        return Array(all.suffix(limit))
    }

    /// Waits until the events published so far have been handed out (tests).
    public func drain() { queue.sync {} }
}

/// An outbound integration: something that receives `AppEvent`s and sends them elsewhere (webhook today, MQTT and
/// Notion later). The daemon forwards every event to every registered integration; each one applies its own
/// filter and privacy level, and must return at once (queue, never block).
public protocol OutboundIntegration: AnyObject, Sendable {
    /// Stable identifier, used in socket method names: `integrations.<id>.*`.
    var id: String { get }
    var isEnabled: Bool { get }
    /// Called for every event published by the hub.
    func receive(_ event: AppEvent)
    /// Delivery state for the UI and the CLI (last attempt, last error, counters).
    func status() -> JSONValue
}

/// Integrations known to the daemon, fed by one hub subscription.
public final class IntegrationRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [OutboundIntegration] = []

    public init(hub: EventHub) {
        hub.subscribe { [weak self] e in
            guard let self else { return }
            for i in self.all() where i.isEnabled { i.receive(e) }
        }
    }

    public func register(_ i: OutboundIntegration) { lock.withLock { items.append(i) } }
    public func all() -> [OutboundIntegration] { lock.withLock { items } }
    public func integration(_ id: String) -> OutboundIntegration? { all().first { $0.id == id } }
}
