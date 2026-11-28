import Foundation

/// Invitation link: everything needed to join a team, in a single text to send by direct message.
///
/// `agentcompanion://rejoindre?serveur=…&invitation=…&code=…&email=…&equipe=…&de=…`
///
/// It carries the invitation secret: like the code it replaces, it never goes through the server or the invitation
/// e-mail. The team name and the inviter's address are for display only: the app does not trust them,
/// the actual team comes from the server and the registry attestation verifies it.
public struct InvitationLink: Equatable, Sendable {
    public static let scheme = "agentcompanion"
    /// Path written in the links this version generates. It stays French so a colleague on an earlier version can
    /// still open the link; `join` is also accepted, for the version that will generate it.
    static let host = "rejoindre"
    static let acceptedHosts: Set<String> = ["rejoindre", "join"]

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
        // `+` and `@` remain allowed in a query: encode them so no reader takes them for a space.
        c.percentEncodedQuery = c.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "@", with: "%40")
        return c.string ?? ""
    }

    /// Reads a link pasted as is or in the middle of a message (« Voici le lien : agentcompanion://… »). Returns nil if the
    /// text does not contain one, or if a field is missing or malformed.
    public init?(text: String) {
        guard let start = text.range(of: Self.scheme + "://", options: .caseInsensitive) else { return nil }
        let tail = text[start.lowerBound...]
        let raw = String(tail.prefix { !$0.isWhitespace && $0 != ">" && $0 != "\"" && $0 != "'" && $0 != ")" })
        guard let c = URLComponents(string: raw), c.scheme?.lowercased() == Self.scheme, Self.acceptedHosts.contains(c.host?.lowercased() ?? "") else { return nil }
        var q: [String: String] = [:]
        for item in c.queryItems ?? [] { if let v = item.value { q[item.name] = v.trimmingCharacters(in: .whitespaces) } }
        guard let server = q["serveur"], let normalized = try? Space.normalizedServer(server),
              let invitation = q["invitation"], !invitation.isEmpty, invitation.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
              let code = q["code"], (try? InvitationSecret(code: code)) != nil,
              let email = q["email"], let mail = SpaceCode.normalizedEmail(email) else { return nil }
        self.init(server: normalized, invitation: invitation, code: code, email: mail,
                  team: q["equipe"].map { String($0.prefix(80)) }, inviter: q["de"].map { String($0.prefix(120)) })
    }
}
