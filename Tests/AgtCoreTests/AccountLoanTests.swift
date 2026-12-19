@testable import AgtCore
import Foundation
import Testing

@Suite struct AccountLoanTests {
    static let fakeToken = "sk-ant-oat01-test-token-1234567890"

    static func channel(_ team: PeerLocalTeam, _ m: PeerTeamTests.Mac) -> SpaceChannel {
        SpaceChannel(team: team.id, account: m.identity.account, device: m.identity.device, keys: m.keys) {
            let st = try PeerTeam.state(team)
            return (st, try PeerTeam.keyring(team, state: st, identity: m.identity, keys: m.keys), st.handles)
        }
    }

    static func packet(_ team: PeerLocalTeam, _ mac: PeerTeamTests.Mac) throws -> AccountLoanPacket {
        AccountLoanPacket(recipientAccount: mac.identity.account, recipientDevice: mac.identity.device,
                          profileLabel: "claude-work", accountUUID: "account-uuid", accountEmail: "owner@example.com",
                          token: fakeToken)
    }

    @Test func tokenReachesOnlyTheChosenMac() throws {
        let (team, joined, admin, guest, _) = try PeerTeamTests.arrival()
        let recipient = try PeerTeam.state(joined).activeDevices.first { $0.id == admin.identity.device }!
        let sealed = try AccountLoanItem.seal(try Self.packet(joined, admin), channel: Self.channel(joined, guest), recipient: recipient)
        let opened = try AccountLoanItem.open(sealed, channel: Self.channel(team, admin))
        #expect(opened.packet.token == Self.fakeToken)
        #expect(opened.authorAccount == guest.identity.account)
        #expect(opened.authorDevice == guest.identity.device)
        #expect(opened.packet.recipientDevice == admin.identity.device)
        // The sender cannot read a token sealed only for the recipient, even with the team key and registry.
        #expect(throws: (any Error).self) { _ = try AccountLoanItem.open(sealed, channel: Self.channel(joined, guest)) }
    }

    @Test func recipientAndProtocolAreChecked() throws {
        let (_, joined, admin, guest, _) = try PeerTeamTests.arrival()
        let recipient = try PeerTeam.state(joined).activeDevices.first { $0.id == guest.identity.device }!
        let wrong = try Self.packet(joined, admin)
        #expect(throws: (any Error).self) {
            _ = try AccountLoanItem.seal(wrong, channel: Self.channel(joined, guest), recipient: recipient)
        }
        let good = try Self.packet(joined, guest)
        var tampered = good
        tampered.marker = "message"
        #expect(throws: (any Error).self) { _ = try tampered.encoded() }
    }

    @Test func replayDoesNotRecreateARemovedLoanAndMetadataHasNoToken() throws {
        let (team, joined, admin, guest, _) = try PeerTeamTests.arrival()
        let recipient = try PeerTeam.state(joined).activeDevices.first { $0.id == admin.identity.device }!
        let sealed = try AccountLoanItem.seal(try Self.packet(joined, admin), channel: Self.channel(joined, guest), recipient: recipient)
        let item = try AccountLoanItem.open(sealed, channel: Self.channel(team, admin))
        var book = AccountLoanBook()
        let first = book.accept(team: team.id, item: item, recipientName: "Camille")
        let replay = book.accept(team: team.id, item: item, recipientName: "Camille")
        #expect(first && !replay)
        _ = book.mark(item.id, status: .removed, configDir: "/Users/b/.claude-loan")
        let afterRemoval = book.accept(team: team.id, item: item, recipientName: "Camille")
        #expect(!afterRemoval)
        let encoded = try JSONEncoder().encode(book)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(Self.fakeToken))
        let decoded = try JSONDecoder().decode(AccountLoanBook.self, from: encoded)
        #expect(decoded.records[item.id]?.status == .removed)
    }

    @Test func launchCommandUsesKeychainReaderWithoutInterpolatingToken() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("account-loan-tests-\(UUID().uuidString)")
        let paths = AgtPaths(supportDir: root)
        let secrets = AccountLoanSecrets(supportDir: paths)
        let packet = AccountLoanPacket(recipientAccount: "b", recipientDevice: "d", profileLabel: "work",
                                       accountUUID: "u", accountEmail: nil, token: Self.fakeToken)
        var incoming = AccountLoanBook()
        let item = AccountLoanItem(id: "loan1", sentAt: 1, packet: packet, authorAccount: "a", authorDevice: "ad", authorName: "A")
        let accepted = incoming.accept(team: "t", item: item, recipientName: "B", now: 1)
        #expect(accepted)
        _ = incoming.mark("loan1", status: .active, configDir: "/Users/b/.claude-loan")
        try secrets.save(incoming)
        defer { try? FileManager.default.removeItem(at: root) }
        let command = ProfileLaunch.command(configDir: "/Users/b/.claude-loan", arguments: ["--resume", "session id"],
                                            agco: "/app/agco", secrets: secrets)
        #expect(command.contains("/app/agco profiles launch"))
        #expect(command.contains("--resume 'session id'"))
        #expect(!command.contains(Self.fakeToken))
        #expect(!command.contains("CLAUDE_CODE_OAUTH_TOKEN="))
        let ordinary = ProfileLaunch.command(configDir: "/Users/b/.claude-own", arguments: [], agco: "/app/agco", secrets: secrets)
        #expect(ordinary == "CLAUDE_CONFIG_DIR=/Users/b/.claude-own claude")
    }

    @Test func keychainTokenIsInjectedOnlyIntoTheBorrowedProfile() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("account-loan-env-\(UUID().uuidString)")
        let keychain = SpaceSecrets(service: "agco-tests-account-loans-\(UUID().uuidString)")
        let secrets = AccountLoanSecrets(supportDir: AgtPaths(supportDir: root), secrets: keychain)
        defer {
            secrets.delete(id: "loan1")
            try? FileManager.default.removeItem(at: root)
        }
        let packet = AccountLoanPacket(recipientAccount: "b", recipientDevice: "d", profileLabel: "work",
                                       accountUUID: "u", accountEmail: nil, token: Self.fakeToken)
        var book = AccountLoanBook()
        let item = AccountLoanItem(id: "loan1", sentAt: 1, packet: packet, authorAccount: "a", authorDevice: "ad", authorName: "A")
        _ = book.accept(team: "t", item: item, recipientName: "B", now: 1)
        _ = book.mark("loan1", status: .active, configDir: "/Users/b/.claude-loan")
        try secrets.save(book)
        try secrets.store(Self.fakeToken, id: "loan1")
        let inherited = ["CLAUDE_CODE_OAUTH_TOKEN": "inherited-token", "ANTHROPIC_API_KEY": "other-account", "PATH": "/bin"]
        let borrowed = ProfileLaunch.environment(configDir: "/Users/b/.claude-loan", base: inherited, secrets: secrets)
        #expect(borrowed["CLAUDE_CODE_OAUTH_TOKEN"] == Self.fakeToken)
        #expect(borrowed["ANTHROPIC_API_KEY"] == nil)
        let ordinary = ProfileLaunch.environment(configDir: "/Users/b/.claude-own", base: inherited, secrets: secrets)
        #expect(ordinary["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(ordinary["ANTHROPIC_API_KEY"] == nil)
    }

    @Test func setupTokenParserDoesNotReturnSurroundingInstructions() {
        let output = "Follow the browser flow.\nYour token is \(Self.fakeToken)\nKeep it secret."
        #expect(AccountLoanSetupToken.parse(output) == Self.fakeToken)
        #expect(AccountLoanSetupToken.parse("no token here") == nil)
    }
}
