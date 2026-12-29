import AgtCore
import SwiftUI

/// State of a space as returned by `space.status`.
struct SpaceStatus: Decodable, Identifiable {
    var server: String
    var email: String
    var accountID: String
    var deviceName: String
    var natsURL: String
    var teams: [Team]
    var canCreateTeam: Bool
    var refreshedAt: Int64?
    var token_present: Bool?
    var keys: String?
    var fingerprint: String?
    var id: String { server }

    struct Team: Decodable, Identifiable {
        enum CodingKeys: String, CodingKey { case id, name, role, created = "cree" }
        var id: String
        var name: String
        var role: String
        var created: Int64?
    }
}

extension SpaceStatus {
    static func keysLabel(_ k: String?) -> String {
        switch k {
        case "enclave": return L("Secure Enclave")
        case "logiciel": return L("keychain")
        default: return L("missing")
        }
    }
}
