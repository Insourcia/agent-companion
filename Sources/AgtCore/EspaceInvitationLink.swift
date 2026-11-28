import Foundation

/// Lien d'invitation : tout ce qu'il faut pour rejoindre une équipe, en un seul texte à envoyer par message direct.
///
/// `agentcompanion://rejoindre?serveur=…&invitation=…&code=…&email=…&equipe=…&de=…`
///
/// Il porte le secret d'invitation : comme le code qu'il remplace, il ne passe jamais par le serveur ni par l'e-mail
/// d'invitation. Le nom de l'équipe et l'adresse de qui invite ne servent qu'à l'affichage : l'app ne s'y fie pas,
/// l'équipe réelle vient du serveur et l'attestation du registre la vérifie.
public struct InvitationLink: Equatable, Sendable {
    public static let scheme = "agentcompanion"
    static let host = "rejoindre"

    public var server: String
    public var invitation: String
    public var code: String
    public var email: String
    public var team: String?
    public var inviter: String?

    public init(server: String, invitation: String, code: String, email: String, team: String? = nil, inviter: String? = nil) {
        self.server = server; self.invitation = invitation; self.code = code; self.email = email
        self.team = team; self.inviter = inviter
    }

    public var url: String {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = Self.host
        var items = [URLQueryItem(name: "serveur", value: server), URLQueryItem(name: "invitation", value: invitation),
                     URLQueryItem(name: "code", value: code), URLQueryItem(name: "email", value: email)]
        if let team, !team.isEmpty { items.append(URLQueryItem(name: "equipe", value: team)) }
        if let inviter, !inviter.isEmpty { items.append(URLQueryItem(name: "de", value: inviter)) }
        c.queryItems = items
        // `+` et `@` restent permis dans une requête : on les encode pour qu'aucun lecteur ne les prenne pour un espace.
        c.percentEncodedQuery = c.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "@", with: "%40")
        return c.string ?? ""
    }

    /// Lit un lien collé tel quel ou au milieu d'un message (« Voici le lien : agentcompanion://… »). Rend nil si le
    /// texte n'en contient pas, ou si un champ manque ou est mal formé.
    public init?(text: String) {
        guard let start = text.range(of: Self.scheme + "://", options: .caseInsensitive) else { return nil }
        let tail = text[start.lowerBound...]
        let raw = String(tail.prefix { !$0.isWhitespace && $0 != ">" && $0 != "\"" && $0 != "'" && $0 != ")" })
        guard let c = URLComponents(string: raw), c.scheme?.lowercased() == Self.scheme, c.host?.lowercased() == Self.host else { return nil }
        var q: [String: String] = [:]
        for item in c.queryItems ?? [] { if let v = item.value { q[item.name] = v.trimmingCharacters(in: .whitespaces) } }
        guard let server = q["serveur"], let normalized = try? Espace.normalizedServer(server),
              let invitation = q["invitation"], !invitation.isEmpty, invitation.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
              let code = q["code"], (try? InvitationSecret(code: code)) != nil,
              let email = q["email"], let mail = EspaceCode.normalizedEmail(email) else { return nil }
        self.init(server: normalized, invitation: invitation, code: code, email: mail,
                  team: q["equipe"].map { String($0.prefix(80)) }, inviter: q["de"].map { String($0.prefix(120)) })
    }
}
