import Foundation

/// Compteur du flux d'événements que le démon pousse aux abonnés de la socket (carte « coalescence et bancs A/B »).
///
/// Il existe pour décider sur mesure : avant de construire une coalescence par entité et un plafond en octets par
/// abonné (à la manière de `ThreadLiveEventCoalescer` / `LiveStreamBudget` de T3 Code), on compte ce qui part
/// vraiment. Trois questions : combien de signalements `notifyChanged` arrivent et combien d'événements en sortent
/// (efficacité du regroupement de 250 ms déjà en place), combien d'octets partent par abonné, et jusqu'où monte la
/// file d'écriture d'un abonné lent (l'écriture sur la socket est bloquante : un abonné qui ne lit plus fait
/// grossir la file de sa connexion).
///
/// Coût : un verrou et quelques additions par événement. Rien n'est écrit sur disque ; les chiffres repartent de
/// zéro à chaque démarrage et se lisent par `daemon.metrics` ou dans le diagnostic.
public final class StreamMetrics: @unchecked Sendable {
    /// Fenêtre glissante, en secondes, du débit récent.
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
    /// Octets en attente d'écriture, par connexion ; seules y figurent les connexions dont la file n'est pas vide.
    private var pending: [ObjectIdentifier: Int64] = [:]
    private var pendingHighWater: Int64 = 0
    /// Événements émis par seconde : `buckets[s % window]` vaut pour la seconde `stamps[s % window]`.
    private var buckets = [Int](repeating: 0, count: StreamMetrics.window)
    private var stamps = [Int64](repeating: -1, count: StreamMetrics.window)
    private var peakPerSecond = 0

    /// `clock` en millisecondes ; remplaçable pour les tests.
    public init(clock: @escaping () -> Int64 = { nowMs() }) {
        self.clock = clock
        self.startedAt = clock()
    }

    /// Un appel à `notifyChanged`, avant regroupement.
    public func notified(tables: Int) {
        lock.lock(); defer { lock.unlock() }
        notifyCalls += 1
        tablesNotified += tables
    }

    /// Un événement diffusé à `subscribers` abonnés, `size` octets chacun.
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

    /// Une réponse à une requête (hors événements), pour situer le volume des événements.
    public func responded(size: Int) {
        lock.lock(); defer { lock.unlock() }
        responseFrames += 1
        responseBytes += Int64(size)
    }

    /// Octets mis en file pour une connexion (avant l'écriture effective).
    public func enqueued(_ conn: ObjectIdentifier, size: Int) {
        lock.lock(); defer { lock.unlock() }
        let p = pending[conn, default: 0] + Int64(size)
        pending[conn] = p
        pendingHighWater = max(pendingHighWater, p)
    }

    /// Octets sortis de la file (écrits, ou abandonnés parce que la connexion est fermée).
    public func dequeued(_ conn: ObjectIdentifier, size: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let p = pending[conn] else { return }
        let left = p - Int64(size)
        // Une file vide sort du tableau : un envoi tardif sur une connexion fermée n'y laisse rien.
        if left > 0 { pending[conn] = left } else { pending.removeValue(forKey: conn) }
    }

    /// Connexion fermée : sa file ne compte plus.
    public func closed(_ conn: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        pending.removeValue(forKey: conn)
    }

    public struct Snapshot: Codable, Sendable, Equatable {
        public var uptime_s: Double
        public var notify_calls: Int
        public var tables_notified: Int
        /// Événements émis, par nom (`db.changed`, `task.progress`, `notify`).
        public var events: [String: Int]
        public var events_total: Int
        /// Envois à des abonnés (un événement compte une fois par abonné).
        public var frames: Int
        public var bytes: Int64
        public var response_frames: Int
        public var response_bytes: Int64
        /// Événements émis sur les `window_s` dernières secondes, et au plus en une seconde depuis le démarrage.
        public var window_s: Int
        public var events_in_window: Int
        public var peak_per_second: Int
        /// Octets en attente d'écriture : la plus longue file en ce moment, et la plus longue vue depuis le démarrage.
        public var pending_bytes_max: Int64
        public var pending_bytes_high_water: Int64
        /// Connexions qui ont des octets en attente.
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

    /// Lignes du diagnostic.
    public static func diagnosticLines(_ s: Snapshot) -> [String] {
        let up = max(s.uptime_s, 1)
        let names = s.events.keys.sorted().map { "\($0) \(s.events[$0]!)" }.joined(separator: ", ")
        let ratio = s.events["db.changed"].map { $0 > 0 ? String(format: "%.1f", Double(s.notify_calls) / Double($0)) : "–" } ?? "–"
        return [
            "## Flux d'événements",
            "- \(s.events_total) événements en \(Int(s.uptime_s)) s (\(String(format: "%.3f", Double(s.events_total) / up))/s) : \(names.isEmpty ? "aucun" : names)",
            "- \(s.events_in_window) sur les \(s.window_s) dernières secondes, au plus \(s.peak_per_second) en une seconde",
            "- \(s.notify_calls) signalements de tables regroupés en \(s.events["db.changed"] ?? 0) db.changed (\(ratio) pour 1)",
            "- envoyé aux abonnés : \(s.frames) trames, \(s.bytes) octets ; réponses : \(s.response_frames) trames, \(s.response_bytes) octets",
            "- file d'écriture : \(s.pending_bytes_max) octets en attente, au plus \(s.pending_bytes_high_water) depuis le démarrage, \(s.connections_waiting) connexions en attente",
        ]
    }
}
