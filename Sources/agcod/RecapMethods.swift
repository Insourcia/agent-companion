import AgtCore
import Foundation

/// Weekly recap: what the app did over the last seven days, numbers only (`WeeklyRecap`).
extension Services {
    static func registerRecapMethods(_ d: Daemon) {
        d.server.register("recap.weekly") { _ in
            try JSONValue.from(try d.db.read { try WeeklyRecap.compute($0) })
        }
    }
}
