import AgtCore
import SwiftUI

/// État d'un espace rendu par `espace.status`.
struct EspaceStatus: Decodable, Identifiable {
    var server: String
    var email: String
    var accountID: String
    var deviceName: String
    var natsURL: String
    var teams: [Team]
    var canCreateTeam: Bool
    var refreshedAt: Int64?
    var jeton_present: Bool?
    var cles: String?
    var empreinte: String?
    var id: String { server }

    struct Team: Decodable, Identifiable {
        var id: String
        var name: String
        var role: String
        var cree: Int64?
    }
}

extension EspaceStatus {
    static func keysLabel(_ k: String?) -> String {
        switch k {
        case "enclave": return L("Secure Enclave")
        case "logiciel": return L("trousseau")
        default: return L("absentes")
        }
    }
}
