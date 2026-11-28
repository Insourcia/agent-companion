@testable import AgtCore
import Foundation
import Testing

/// Team journey against a real space server (compose from `deploy/`, `MAIL=journal`). Runs only with
/// `AGCO_ESPACE_ESSAI=<compose project>`; sign-in codes are read from the `comptes` service log.
/// Several Macs are simulated with software keys and local in-memory stores.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGCO_ESPACE_ESSAI"] != nil))
struct SpaceIntegrationTests {
    let project = ProcessInfo.processInfo.environment["AGCO_ESPACE_ESSAI"] ?? ""
    let url = ProcessInfo.processInfo.environment["AGCO_ESPACE_URL"] ?? "http://127.0.0.1:8090"
    let deployDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("deploy").path

    func logs() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["docker", "compose", "-p", project, "logs", "--no-color", "comptes"]
        p.currentDirectoryURL = URL(fileURLWithPath: deployDir)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":/usr/local/bin:/opt/homebrew/bin"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Last code sent to `email` after `skip` codes already seen.
    func code(for email: String, after seen: Int) throws -> String {
        for _ in 0..<20 {
            let parts = logs().components(separatedBy: "à \(email) : Code de connexion").dropFirst()
            if parts.count > seen, let last = parts.last,
               let r = last.range(of: #"Votre code de connexion à [^:]+: (\d{6})"#, options: .regularExpression) {
                return String(last[r].suffix(6))
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw SpaceError.transport("pas de code pour \(email) dans le journal")
    }

    func login(_ email: String, name: String) throws -> SpaceTeamClient {
        let seen = logs().components(separatedBy: "à \(email) : Code de connexion").count - 1
        let c = SpaceClient(server: url)
        try c.askCode(email: email)
        let keys = try DeviceKeys.generate(preferEnclave: false)
        let v = try c.verify(email: email, code: try code(for: email, after: seen), deviceName: name, keys: keys)
        return SpaceTeamClient(server: url, token: v.token, accountID: v.accountID, email: email, deviceID: v.deviceID, keys: keys, store: MemorySpaceStore())
    }

    @Test func fullTeamJourney() throws {
        let nina = try login("essai@exemple.fr", name: "Mac de Nina")
        let team = try SpaceClient(server: url).createTeam(name: "Essai chiffré", token: nina.token).id
        let recovery = try #require(try nina.createRegistry(team, recovery: true))
        var rs = try nina.status(team)
        #expect(rs.epoch == 1 && rs.admin && rs.recovery && rs.readable == [1])

        // Victor's invitation: out-of-band code, proof, approval, attestation verified on Victor's side.
        let victorEmail = "victor.\(Int.random(in: 100_000...999_999))@exemple.fr"
        let inv = try nina.invite(team, email: victorEmail)
        let victor = try login(victorEmail, name: "Mac de Victor")
        // A mistyped code goes through on the invitee's side (the server only has the secret's fingerprint); the admin
        // sees a wrong proof and cannot approve. A new answer with the right code replaces the first one.
        try victor.join(invitation: inv.id, code: InvitationSecret.generate().code)
        #expect(try nina.teamInvitations(team).first { $0.id == inv.id }?.status == .proof_invalid)
        #expect(throws: SpaceError.self) { try nina.approve(team, invitation: inv.id) }
        try victor.join(invitation: inv.id, code: inv.code)
        #expect(try nina.teamInvitations(team).first { $0.id == inv.id }?.status == .proof_ok)
        try nina.approve(team, invitation: inv.id)
        let vs = try victor.status(team)
        #expect(vs.readable == [1] && !vs.admin && vs.team_fingerprint == rs.team_fingerprint && vs.refused_keys.isEmpty)
        #expect(victor.store.anchor(team: team) != nil)
        // The address in the registry is the one Nina typed; short names are derived from it.
        #expect(vs.devices.first { $0.isMe }?.email == victorEmail)
        #expect(try victor.verifiedState(team).handles.count == 2)
        // A member invites no one but themselves, and does not replace a colleague's envelope.
        #expect(throws: SpaceError.self) { try victor.invite(team, email: "intrus@exemple.fr") }
        // No way left to submit an envelope outside a registry entry; and an entry the apps would reject (here a
        // role changed by a member) is rejected by the server before entering the registry.
        #expect(throws: SpaceError.self) {
            try victor.call("PUT", "/v1/equipes/\(team)/enveloppes", ["epoque": 1, "enveloppes": [
                nina.deviceID: try EpochKey.generate(epoch: 1).envelope(team: team, for: try nina.me())]])
        }
        let before = try nina.verifiedState(team)
        #expect(throws: SpaceError.self) {
            let st = try victor.verifiedState(team)
            let e = try RegistryWriter(team: team, me: try victor.me(), keys: victor.keys).setRole(account: victor.accountID, admin: true, state: st)
            _ = try victor.call("POST", "/v1/equipes/\(team)/registre", e.request())
        }
        #expect(try nina.verifiedState(team).seq == before.seq)

        // Team content written by Nina, read by Victor.
        let rState = try nina.verifiedState(team)
        let card = try TeamSealed.seal(Data("même sujet".utf8), usage: "cartes", key: try nina.keyring(team, state: rState).key(1),
                                       team: team, author: nina.deviceID, keys: nina.keys)
        let vState = try victor.verifiedState(team)
        #expect(try card.open(usage: "cartes", state: vState, keyring: try victor.keyring(team, state: vState)) == Data("même sujet".utf8))

        // Victor's second Mac: unknown to the registry until the first one hands it a code. Victor, a plain member,
        // invites himself; the code typed on the second Mac proves its keys to the first, and the attestation
        // proves the registry to the second.
        Thread.sleep(forTimeInterval: 61) // one code per address per minute
        let victor2 = try login(victorEmail, name: "Second Mac de Victor")
        #expect(throws: SpaceCryptoError.self) { try victor2.status(team) }
        #expect(try victor.status(team).to_confirm.map(\.id) == [victor2.deviceID])
        let own = try victor.inviteOwnDevice(team)
        #expect(try victor.receivedInvitations().isEmpty)   // the Mac that created the code does not offer it to itself
        #expect(try victor2.receivedInvitations().map(\.id) == [own.id])
        try victor2.join(invitation: own.id, code: own.code)
        let mine = try #require(try victor.teamInvitations(team).first { $0.id == own.id })
        #expect(mine.isMine && mine.status == .proof_ok)
        try victor.approve(team, invitation: own.id)
        #expect(try victor2.status(team).readable == [1])
        #expect(victor2.store.anchor(team: team) == victor.store.anchor(team: team))

        // Victor revokes his second Mac; the admin removes it from the registry on its next read (epoch 2).
        try SpaceClient(server: url).revokeDevice(victor2.deviceID, token: victor.token)
        rs = try nina.status(team)
        #expect(rs.removed == [victor2.deviceID] && rs.epoch == 2 && rs.readable == [1, 2])
        #expect(try victor.status(team).readable == [1, 2])

        // Victor leaves the team: epoch 3, which he cannot read.
        try nina.removeMember(team, account: victor.accountID)
        rs = try nina.status(team)
        #expect(rs.epoch == 3 && rs.devices.map(\.id) == [nina.deviceID] && rs.readable == [1, 2, 3])
        #expect(throws: (any Error).self) { try victor.status(team) }

        // The recovery key reads every epoch back.
        #expect(try TeamKeyring(state: try nina.verifiedState(team), recovery: recovery).epochs == [1, 2, 3])
    }
}
