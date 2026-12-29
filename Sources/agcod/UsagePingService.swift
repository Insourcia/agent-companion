import AgtCore
import Foundation
import GRDB

/// Sends the anonymous daily ping (`UsagePing`): checked every hour, sent once per calendar day, by published builds
/// only (signed update feed in the bundle), never when turned off. A failed send is retried at the next check.
extension Services {
    nonisolated(unsafe) static var usagePingTimer: DispatchSourceTimer?

    /// A published copy: its Info.plist carries the update signing key, which local builds do not have.
    static func isPublishedBuild(_ d: Daemon) -> Bool {
        guard let app = d.app?.path else { return false }
        let plist = NSDictionary(contentsOf: URL(fileURLWithPath: app).appendingPathComponent("Contents/Info.plist"))
        return plist?["SUPublicEDKey"] != nil
    }

    static func startUsagePing(_ d: Daemon) {
        d.server.register("analytics.status") { _ in
            try d.db.write { db in
                ["enabled": .bool(try UsagePing.isEnabled(db)), "published_build": .bool(isPublishedBuild(d)),
                 "install_id": .string(try UsagePing.installID(db)),
                 "last_day": try UsagePing.setting(db, UsagePing.lastDayKey).map { .string($0.trimmingCharacters(in: CharacterSet(charactersIn: "\""))) } ?? .null,
                 "properties": try JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: UsagePing.properties(db, now: nowMs(), version: AgtIdentity.version, build: d.app?.build)
                                                    .filter { !$0.key.hasPrefix("$") }, options: [.sortedKeys]))]
            }
        }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 120, repeating: 3600)
        t.setEventHandler { sendUsagePingIfDue(d) }
        t.resume()
        usagePingTimer = t
    }

    static func sendUsagePingIfDue(_ d: Daemon) {
        guard isPublishedBuild(d) else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        let today = f.string(from: Date())
        guard let body: Data = try? d.db.write({ db in
            guard try UsagePing.isEnabled(db), try UsagePing.setting(db, UsagePing.lastDayKey) != "\"\(today)\"" else { return nil }
            return try UsagePing.payload(distinctID: try UsagePing.installID(db),
                                         properties: try UsagePing.properties(db, now: nowMs(), version: AgtIdentity.version, build: d.app?.build))
        }) else { return }
        var req = URLRequest(url: UsagePing.endpoint, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        URLSession.shared.dataTask(with: req) { _, resp, error in
            guard error == nil, let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
                AgtLog.shared.info("ping d'usage non envoyé : \(error.map { "\($0)" } ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")")
                return
            }
            _ = try? d.db.write { db in
                try db.execute(sql: "INSERT OR REPLACE INTO settings(key, value) VALUES(?, ?)", arguments: [UsagePing.lastDayKey, "\"\(today)\""])
            }
        }.resume()
    }
}
