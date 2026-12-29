import AgtCore
import Foundation

/// `space.team.*`, `space.invite`… methods: a team's encrypted registry, invitations, devices, members and
/// recovery key (ticket "App: end-to-end encryption and registry"). The work is done by `SpaceTeamClient`
/// (AgtCore); here, only the parameters and the responses.
extension Services {
    static func registerSpaceTeamMethods(_ d: Daemon) {
        let s = d.server

        // A team's verified state; an admin removes devices gone from the server along the way.
        s.register("space.team.status") { p in
            let team = try string(p, "team")
            let st = try spaceRun { try teamClient(d, p).status(team) }
            spaceRegistryChanged(team)   // the read may have removed devices gone from the server (new epoch)
            return try JSONValue.from(st)
        }

        // Keys for a team created without them (network failure at creation).
        s.register("space.team.keys") { p in
            let team = try string(p, "team")
            let r = try spaceRun { try teamClient(d, p).createRegistry(team, recovery: p?["recovery"]?.boolValue ?? false) }
            spaceRegistryChanged(team)
            return ["team": .string(team), "recovery_key": r.map { .string($0.text) } ?? .null]
        }

        // Invitation: the code is returned once, to be passed on out of band; this Mac keeps it to verify the proof.
        // The invitation link carries the server, the invitation and the code: the invitee has nothing to copy.
        s.register("space.invite") { p in
            let team = try string(p, "team"), email = try string(p, "email").trimmingCharacters(in: .whitespaces)
            let client = try teamClient(d, p)
            let inv = try spaceRun { try client.invite(team, email: email) }
            return ["invitation": .string(inv.id), "code": .string(inv.code),
                    "link": .string(invitationLink(d, client.server, team: team, invitation: inv.id, code: inv.code, email: email))]
        }

        s.register("space.team.invitations") { p in
            let team = try string(p, "team")
            return ["invitations": try JSONValue.from(try spaceRun { try teamClient(d, p).teamInvitations(team) })]
        }

        s.register("space.approve") { p in
            let team = try string(p, "team"), inv = try string(p, "invitation")
            try spaceRun { try teamClient(d, p).approve(team, invitation: inv) }
            spaceRegistryChanged(team)
            return ["approved": .string(inv)]
        }

        // Invitation still open, cancelled by an admin or by its creator; its code is forgotten.
        s.register("space.invitation.cancel") { p in
            let team = try string(p, "team"), inv = try string(p, "invitation")
            try spaceRun { try teamClient(d, p).cancelInvitation(team, invitation: inv) }
            return ["cancelled": .string(inv)]
        }

        s.register("space.invitations") { p in
            ["invitations": try JSONValue.from(try spaceRun { try teamClient(d, p).receivedInvitations() })]
        }

        s.register("space.join") { p in
            let inv = try string(p, "invitation"), code = try string(p, "code")
            try spaceRun { try teamClient(d, p).join(invitation: inv, code: code) }
            return ["responded": .string(inv)]
        }

        // Another Mac on this account: an invitation to its own address. The code, returned once, is typed on that
        // Mac ("Invitations reçues"); approval then happens here, as for a teammate.
        s.register("space.device.add") { p in
            let team = try string(p, "team")
            let client = try teamClient(d, p)
            let inv = try spaceRun { try client.inviteOwnDevice(team) }
            return ["invitation": .string(inv.id), "code": .string(inv.code),
                    "link": .string(invitationLink(d, client.server, team: team, invitation: inv.id, code: inv.code, email: client.email))]
        }

        s.register("space.member.remove") { p in
            let team = try string(p, "team"), account = try string(p, "account")
            try spaceRun { try teamClient(d, p).removeMember(team, account: account) }
            spaceRegistryChanged(team)
            return ["removed": .string(account)]
        }

        s.register("space.member.role") { p in
            let team = try string(p, "team"), account = try string(p, "account")
            let admin = p?["admin"]?.boolValue ?? false
            try spaceRun { try teamClient(d, p).setRole(team, account: account, admin: admin) }
            spaceRegistryChanged(team)
            return ["account": .string(account), "admin": .bool(admin)]
        }

        // Recovery key: returned once, to be written down off the Mac.
        s.register("space.recovery") { p in
            let team = try string(p, "team")
            let r = try spaceRun { try teamClient(d, p).addRecovery(team) }
            spaceRegistryChanged(team)
            return ["recovery_key": .string(r.text)]
        }
    }

    static func invitationLink(_ d: Daemon, _ server: String, team: String, invitation: String, code: String, email: String) -> String {
        let a = spaceAccounts(d).first { $0.server == server }
        return InvitationLink(server: server, invitation: invitation, code: code, email: email,
                              team: a?.teams.first { $0.id == team }?.name, inviter: a?.email).url
    }
}
