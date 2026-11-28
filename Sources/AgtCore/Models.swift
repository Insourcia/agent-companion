import Foundation
import GRDB

public struct ProfileRow: Codable, Sendable, FetchableRecord, Hashable {
    public var id: Int64
    public var agent: String
    public var configDir: String
    public var label: String?
    public var enabled: Bool
    /// The folder's Claude account (`oauthAccount.accountUuid`), NULL until it has been read.
    public var accountUUID: String?
    public var accountEmail: String?

    public init(row: Row) throws {
        id = row["id"]; agent = row["agent"]; configDir = row["config_dir"]; label = row["label"]
        enabled = (row["enabled"] as Int?) == 1
        accountUUID = row["account_uuid"]; accountEmail = row["account_email"]
    }
    public static func fetchAll(_ db: Database) throws -> [ProfileRow] {
        try ProfileRow.fetchAll(db, sql: "SELECT * FROM profiles ORDER BY config_dir")
    }
    public var displayLabel: String { label ?? (configDir as NSString).lastPathComponent }
}
