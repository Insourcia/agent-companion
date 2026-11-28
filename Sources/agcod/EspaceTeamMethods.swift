import AgtCore
import Foundation

/// Méthodes `espace.equipe.*`, `espace.inviter`… : registre chiffré, invitations, appareils, membres et clé de
/// secours d'une équipe (ticket « App : chiffrement de bout en bout et registre »). Le travail est fait par
/// `EspaceTeamClient` (AgtCore) ; ici, seulement les paramètres et les réponses.
extension Services {
    static func registerEspaceTeamMethods(_ d: Daemon) {
        let s = d.server

        // État vérifié d'une équipe ; un admin y retire au passage les appareils partis du serveur.
        s.register("espace.equipe.etat") { p in
            let team = try string(p, "equipe")
            let st = try espaceRun { try teamClient(d, p).status(team) }
            espaceRegistryChanged(team)   // la lecture a pu retirer des appareils partis (nouvelle époque)
            return try JSONValue.from(st)
        }

        // Clés d'une équipe créée sans elles (échec réseau à la création).
        s.register("espace.equipe.cles") { p in
            let team = try string(p, "equipe")
            let r = try espaceRun { try teamClient(d, p).createRegistry(team, recovery: p?["secours"]?.boolValue ?? false) }
            espaceRegistryChanged(team)
            return ["equipe": .string(team), "cle_secours": r.map { .string($0.text) } ?? .null]
        }

        // Invitation : le code est rendu une fois, à transmettre hors bande ; ce Mac le garde pour vérifier la preuve.
        // Le lien d'invitation porte le serveur, l'invitation et le code : l'invité n'a plus rien à recopier.
        s.register("espace.inviter") { p in
            let team = try string(p, "equipe"), email = try string(p, "email").trimmingCharacters(in: .whitespaces)
            let client = try teamClient(d, p)
            let inv = try espaceRun { try client.invite(team, email: email) }
            return ["invitation": .string(inv.id), "code": .string(inv.code),
                    "lien": .string(invitationLink(d, client.server, team: team, invitation: inv.id, code: inv.code, email: email))]
        }

        s.register("espace.equipe.invitations") { p in
            let team = try string(p, "equipe")
            return ["invitations": try JSONValue.from(try espaceRun { try teamClient(d, p).teamInvitations(team) })]
        }

        s.register("espace.approuver") { p in
            let team = try string(p, "equipe"), inv = try string(p, "invitation")
            try espaceRun { try teamClient(d, p).approve(team, invitation: inv) }
            espaceRegistryChanged(team)
            return ["approuvee": .string(inv)]
        }

        // Invitation encore ouverte, annulée par un admin ou par celui qui l'a créée ; son code est oublié.
        s.register("espace.invitation.annuler") { p in
            let team = try string(p, "equipe"), inv = try string(p, "invitation")
            try espaceRun { try teamClient(d, p).cancelInvitation(team, invitation: inv) }
            return ["annulee": .string(inv)]
        }

        s.register("espace.invitations") { p in
            ["invitations": try JSONValue.from(try espaceRun { try teamClient(d, p).receivedInvitations() })]
        }

        s.register("espace.rejoindre") { p in
            let inv = try string(p, "invitation"), code = try string(p, "code")
            try espaceRun { try teamClient(d, p).join(invitation: inv, code: code) }
            return ["repondu": .string(inv)]
        }

        // Autre Mac de ce compte : une invitation à sa propre adresse. Le code, rendu une fois, se tape sur ce Mac-là
        // (Invitations reçues) ; l'approbation se fait ensuite ici, comme pour un collègue.
        s.register("espace.appareil.ajouter") { p in
            let team = try string(p, "equipe")
            let client = try teamClient(d, p)
            let inv = try espaceRun { try client.inviteOwnDevice(team) }
            return ["invitation": .string(inv.id), "code": .string(inv.code),
                    "lien": .string(invitationLink(d, client.server, team: team, invitation: inv.id, code: inv.code, email: client.email))]
        }

        s.register("espace.membre.retirer") { p in
            let team = try string(p, "equipe"), account = try string(p, "compte")
            try espaceRun { try teamClient(d, p).removeMember(team, account: account) }
            espaceRegistryChanged(team)
            return ["retire": .string(account)]
        }

        s.register("espace.membre.role") { p in
            let team = try string(p, "equipe"), account = try string(p, "compte")
            let admin = p?["admin"]?.boolValue ?? false
            try espaceRun { try teamClient(d, p).setRole(team, account: account, admin: admin) }
            espaceRegistryChanged(team)
            return ["compte": .string(account), "admin": .bool(admin)]
        }

        // Clé de secours : rendue une fois, à noter hors du Mac.
        s.register("espace.secours") { p in
            let team = try string(p, "equipe")
            let r = try espaceRun { try teamClient(d, p).addRecovery(team) }
            espaceRegistryChanged(team)
            return ["cle_secours": .string(r.text)]
        }
    }

    static func invitationLink(_ d: Daemon, _ server: String, team: String, invitation: String, code: String, email: String) -> String {
        let a = espaceAccounts(d).first { $0.server == server }
        return InvitationLink(server: server, invitation: invitation, code: code, email: email,
                              team: a?.teams.first { $0.id == team }?.name, inviter: a?.email).url
    }
}
