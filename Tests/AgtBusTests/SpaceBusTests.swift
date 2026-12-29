@testable import AgtBus
@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Cards and messages of a space team against a throwaway `nats-server -js` (127.0.0.1, random port): the `cartes`
/// bucket and the `MESSAGES` stream are created here the way the space server does. The auth callout is not
/// involved (compose integration test: `SpaceIntegrationTests`); encryption is.
@Suite(.serialized) struct SpaceBusTests {
    static let available = TeamKVIntegrationTests.available
    static var nats: String { TeamKVIntegrationTests.binary("nats")! }

    static func spaceConfig(_ server: TeamKVIntegrationTests.Server, identity: String) -> BusConfig {
        let link = SpaceLink(server: "http://127.0.0.1:1", team: SpaceFixture.team, teamName: "Essai", conn: .server(server.url))
        return BusConfig(name: BusConfig.spaceName(team: SpaceFixture.team), identity: identity, url: server.url, stream: "MESSAGES",
                         marker: "", dir: server.dir, home: server.dir, local: false, space: link)
    }

    static func provision(_ server: TeamKVIntegrationTests.Server) throws {
        try TeamKV(nats: nats, url: server.url, bucket: SpaceChannel.cardsBucket).createBucket(ttl: "1h")
        let (st, out) = NatsCLI.run(nats, ["--server", server.url, "stream", "add", "MESSAGES", "--subjects", "msg.>", "--storage", "file",
                                           "--retention", "limits", "--max-age", "30d", "--defaults"], timeout: 10)
        guard st == 0 else { throw AgtError.internalError("flux MESSAGES : \(out)") }
        let (ost, oout) = NatsCLI.run(nats, ["--server", server.url, "object", "add", SpaceKit.bucket, "--storage", "file"], timeout: 10)
        guard ost == 0 else { throw AgtError.internalError("objets kit : \(oout)") }
        let (est, eout) = NatsCLI.run(nats, ["--server", server.url, "object", "add", SpaceChannel.sendsBucket, "--storage", "file"], timeout: 10)
        guard est == 0 else { throw AgtError.internalError("objets envois : \(eout)") }
    }

    @Test(.enabled(if: available, "binaires nats absents")) func cardsAreSealedOwnedAndReadAcrossTheTeam() throws {
        let server = try TeamKVIntegrationTests.Server()
        try Self.provision(server)
        let fx = try SpaceFixture()
        let conn = NatsConn.server(server.url)
        let rch = fx.channel(fx.nina), bch = fx.channel(fx.bob)
        let rk = SpaceKV(nats: Self.nats, conn: conn, channel: rch)
        let vk = SpaceKV(nats: Self.nats, conn: conn, channel: fx.channel(fx.victor))
        let bk = SpaceKV(nats: Self.nats, conn: conn, channel: bch)
        #expect(rk.bucketState().exists)

        let card = #"{"repo":"gitlab.com/acme/app","branch":"feat/export"}"#
        try rk.put("nina.s1", Data(card.utf8))
        try bk.put("bob.b1", Data(#"{"repo":"x"}"#.utf8))
        #expect(try vk.get("nina.s1") == card)
        #expect(try Set(vk.all().map(\.key)) == ["nina.s1", "bob.b1"])

        // The server only sees opaque names and ciphertext.
        let raw = rk.inner
        let names = try raw.keys()
        #expect(names.count == 2 && names.allSatisfy(SpaceKV.isOpaque))
        let stored = try #require(try raw.get(try rch.opaqueKey("nina.s1")))
        #expect(!stored.contains("acme") && !stored.contains("nina.s1") && !stored.contains("feat/export"))

        // Victor writes under one of Nina's keys: ignored by everyone. The server moves a value: ignored too.
        try vk.put("nina.faux", Data("{}".utf8))
        try raw.put(try rch.opaqueKey("victor.copie"), Data(stored.utf8))
        #expect(try Set(rk.all().map(\.key)) == ["nina.s1", "bob.b1"])
        #expect(try rk.get("victor.copie") == nil)

        // `_espace` says which repositories each Mac follows: only an admin (Nina) writes it, the others read it.
        // Victor does not write it through the app; and if he writes it anyway, through the nats client, nobody
        // reads it and it does not take the key.
        #expect(rk.writesSpace && !vk.writesSpace)
        #expect(throws: AgtError.self) { try vk.create(TeamKeys.space, Data(#"{"nom":"Faux"}"#.utf8)) }
        let forged = try fx.channel(fx.victor).sealEntry(Data(#"{"nom":"Faux","depots":["github.com/nina"]}"#.utf8), key: TeamKeys.space)
        try raw.put(forged.name, forged.value)
        #expect(try rk.entry(TeamKeys.space) == nil && vk.get(TeamKeys.space) == nil && bk.get(TeamKeys.space) == nil)
        try rk.create(TeamKeys.space, Data(#"{"nom":"Essai"}"#.utf8))
        #expect(throws: TeamKVError.conflict(TeamKeys.space)) { try rk.create(TeamKeys.space, Data("{}".utf8)) }
        let e = try #require(try rk.entry(TeamKeys.space))
        #expect(String(decoding: e.value, as: UTF8.self) == #"{"nom":"Essai"}"#)
        #expect(throws: TeamKVError.conflict(TeamKeys.space)) { try rk.update(TeamKeys.space, Data("{}".utf8), revision: e.revision + 7) }
        #expect(throws: AgtError.self) { try vk.update(TeamKeys.space, Data("{}".utf8), revision: e.revision) }
        try rk.update(TeamKeys.space, Data(#"{"nom":"Essai 2"}"#.utf8), revision: e.revision)
        #expect(try vk.get(TeamKeys.space) == #"{"nom":"Essai 2"}"#)
        let check = vk.checkAccess(identity: "victor")
        #expect(check.write && check.read && check.cleaned)

        // Bob leaves the team: his card is no longer read, and he cannot read what is written in the new epoch.
        try fx.removeBob()
        rch.invalidate(); bch.invalidate()
        #expect(try !rk.all().map(\.key).contains("bob.b1"))
        try rk.put("nina.s2", Data(#"{"apres":true}"#.utf8))
        #expect(try bk.get("nina.s2") == nil)
        #expect(try vk.get("nina.s2") == #"{"apres":true}"#)

        // Carol arrives after the rotation: she reads cards from before and after, and the others read hers.
        let carol = try fx.addMember("carol")
        let ck = SpaceKV(nats: Self.nats, conn: conn, channel: fx.channel(carol))
        #expect(try ck.get("nina.s1") == card && ck.get(TeamKeys.space) == #"{"nom":"Essai 2"}"#)
        try ck.put("carol.c1", Data("{}".utf8))
        #expect(try rk.get("carol.c1") == "{}")
        _ = server
    }

    /// The team service publishes its cards in the encrypted bucket and matches a teammate's, without changing
    /// anything in its logic: only the keys and the values go through the channel.
    @Test(.enabled(if: available, "binaires nats absents")) func teamServiceRunsOnTheSealedBucket() throws {
        let server = try TeamKVIntegrationTests.Server()
        try Self.provision(server)
        let fx = try SpaceFixture()
        let t0 = nowMs()
        let pool = try TeamKVIntegrationTests().database(now: t0, name: "Nina")
        let svc = TeamService(db: pool, natsPath: Self.nats)
        let cfg = Self.spaceConfig(server, identity: "nina")
        let rch = fx.channel(fx.nina)
        svc.resolveBus = { _ in cfg }
        svc.spaceChannel = { _ in rch }
        svc.repoInfo = { cwd in
            cwd == TeamKVIntegrationTests.root ? TeamRepoInfo(root: cwd, remote: TeamKVIntegrationTests.remote, branch: "feat/export-timeouts")
                : TeamRepoInfo(root: cwd, remote: "github.com/nina/blog", branch: "main")
        }
        try svc.tick(now: t0)
        #expect(svc.currentStatus().state == "actif" && svc.currentStatus().bucket == "cartes")

        let vk = SpaceKV(nats: Self.nats, conn: cfg.conn, channel: fx.channel(fx.victor))
        let mine = try #require(try vk.get("nina.s-suivie").flatMap(TeamCard.decode))
        #expect(mine.repo == TeamKVIntegrationTests.remote && mine.name == "Nina")
        #expect(try vk.all().contains { $0.key == TeamKeys.presence("nina") })

        let victor = TeamCard(person: "victor", name: "Victor", session: "v-1", repo: TeamKVIntegrationTests.remote, branch: "feat/export-timeouts",
                              title: "Timeouts", summary: nil, tags: [], files: ["src/scraper.py"], tickets: [], state: "vivante",
                              lastActivity: nil, updatedAt: t0)
        try vk.put(victor.key, try victor.encoded())
        try svc.tick(now: t0 + 3 * 60_000)
        let r = try pool.read { try TeamReport.load($0, days: 7, now: t0 + 3 * 60_000) }
        #expect(r.pairs == 1 && r.items.first?.otherName == "Victor")
        #expect(svc.currentStatus().colleagues == 1)
        _ = server
    }

    /// Team kit: published by an admin, read by the members, proposed by a member and accepted; a kit signed by
    /// a member is ignored; a member who arrived after a rotation reads it too.
    @Test(.enabled(if: available, "binaires nats absents")) func kitIsPublishedProposedAndAccepted() throws {
        let server = try TeamKVIntegrationTests.Server()
        try Self.provision(server)
        let fx = try SpaceFixture()
        let conn = NatsConn.server(server.url)
        let rch = fx.channel(fx.nina), vch = fx.channel(fx.victor)
        let rk = SpaceKit(nats: Self.nats, conn: conn, channel: rch), vk = SpaceKit(nats: Self.nats, conn: conn, channel: vch)
        #expect(try vk.current() == nil)

        let plugin = KitPlugin(name: "outils", version: "1.0.0", files: [
            KitFile(path: ".claude-plugin/plugin.json", executable: false, data: Data(#"{"name":"outils"}"#.utf8)),
            KitFile(path: ".mcp.json", executable: false, data: Data(#"{"mcpServers":{"acme":{"command":"agco"}}}"#.utf8)),
        ])
        let first = KitBundle(note: "v1", claudeMd: "Répondre en français.", settings: ["env": ["EQUIPE": "x"]],
                              skills: [KitSkillSource(repo: "gitlab.com/acme/team-skills", skills: ["code-review"])], plugins: [plugin])
        #expect(throws: AgtError.self) { try vk.publish(first) }      // Victor is not an admin
        let v1 = try rk.publish(first, now: 1000)
        #expect(v1.version == 1 && v1.publishedBy == "nina")
        let seen = try #require(try vk.current())
        #expect(seen == v1 && seen.digest == first.digest)

        // The server sees neither the names nor the content.
        let names = try rk.names()
        #expect(names.count == 1 && names.allSatisfy(SpaceKV.isOpaque))
        let raw = try #require(try rk.get(names[0]))
        #expect(!String(decoding: raw, as: UTF8.self).contains("acme") && !String(decoding: raw, as: UTF8.self).contains("outils"))

        // Victor proposes a change; Nina sees it and accepts it.
        var next = v1
        next.claudeMd = "Répondre en français. Toujours trash."
        let prop = try vk.propose(next, note: "règle trash")
        #expect(prop.base == 1 && prop.by == "victor" && prop.bundle.version == 0)
        let pending = try rk.proposals()
        #expect(pending.map(\.id) == [prop.id] && pending[0].bundle.claudeMd == next.claudeMd)
        let v2 = try rk.accept(prop.id, now: 2000)
        #expect(v2.version == 2 && v2.claudeMd == next.claudeMd && v2.publishedBy == "nina")
        #expect(try vk.proposals().isEmpty && vk.current()?.version == 2)
        #expect(throws: AgtError.self) { try rk.removeProposal("absente") }

        // Victor writes a kit under the published kit's name: it is ignored (signed by a member).
        let forged = try vch.sealEntry(try JSONEncoder().encode(next), key: "kit", usage: SpaceChannel.kitUsage)
        try vk.put(forged.name, forged.value)
        #expect(try rk.current() == nil)
        let v3 = try rk.publish(v2, now: 3000)
        #expect(v3.version == 1)   // the unreadable kit does not count: numbering starts over

        // Rotation, then Carol arrives: she reads the kit published in epoch 1 (her key unrolls the chain).
        try fx.removeBob()
        rch.invalidate(); vch.invalidate()
        let carol = try fx.addMember("carol")
        let ck = SpaceKit(nats: Self.nats, conn: conn, channel: fx.channel(carol))
        #expect(try ck.current() == v3)
        try ck.propose(v3, note: nil)
        #expect(try rk.proposals().map(\.by) == ["carol"])
        _ = server
    }

    func busService(_ pool: DatabasePool, _ cfg: BusConfig, _ ch: SpaceChannel) -> BusService {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("agco-espace-bus-\(UUID().uuidString)", isDirectory: true)
        let svc = BusService(db: pool, supportDir: home, helpersDir: nil, teamHome: home)
        svc.spaceConfigs = { [cfg] }
        svc.spaceChannel = { _ in ch }
        return svc
    }

    func messages(_ pool: DatabasePool, waitFor n: Int) throws -> [(sender: String, recipient: String, text: String)] {
        var rows: [(String, String, String)] = []
        for _ in 0..<40 {
            rows = try pool.read { try Row.fetchAll($0, sql: "SELECT sender, recipient, text FROM bus_messages ORDER BY seq") }
                .map { ($0["sender"], $0["recipient"], $0["text"]) }
            if rows.count >= n { break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return rows.map { (sender: $0.0, recipient: $0.1, text: $0.2) }
    }

    /// Messages: a direct one is read only by its recipient (and the sender's Macs), a broadcast by everyone; a
    /// message claiming to come from another member is rejected. The stream carries only ciphertext.
    @Test(.enabled(if: available, "binaires nats absents")) func messagesTravelSealedOnTheStream() throws {
        let server = try TeamKVIntegrationTests.Server()
        try Self.provision(server)
        let fx = try SpaceFixture()
        let t0 = nowMs()
        let (rp, vp, bp) = (try TeamKVIntegrationTests().database(now: t0), try TeamKVIntegrationTests().database(now: t0),
                            try TeamKVIntegrationTests().database(now: t0))
        let vch = fx.channel(fx.victor)
        let nina = busService(rp, Self.spaceConfig(server, identity: "nina"), fx.channel(fx.nina))
        let victor = busService(vp, Self.spaceConfig(server, identity: "victor"), vch)
        let bob = busService(bp, Self.spaceConfig(server, identity: "bob"), fx.channel(fx.bob))
        for s in [nina, victor, bob] { s.start() }
        defer { for s in [nina, victor, bob] { s.shutdown() } }
        for _ in 0..<40 where ![nina, victor, bob].allSatisfy({ $0.currentStates().first?.status == "connecte" }) {
            Thread.sleep(forTimeInterval: 0.25)
        }
        let bus = BusConfig.spaceName(team: SpaceFixture.team)

        _ = try nina.send(bus: bus, to: "victor", text: "salut Victor", scope: nil, thread: nil, file: nil, session: nil)
        #expect(try messages(vp, waitFor: 1).map(\.text) == ["salut Victor"])
        #expect(try messages(rp, waitFor: 1).map(\.recipient) == ["victor"])
        _ = try nina.send(bus: bus, to: "all", text: "à tous", scope: "info", thread: nil, file: nil, session: nil)
        #expect(try messages(bp, waitFor: 1).map(\.text) == ["à tous"])   // the direct one to Victor is not for Bob
        #expect(try messages(vp, waitFor: 2).map(\.text) == ["salut Victor", "à tous"])
        #expect(throws: AgtError.self) { try nina.send(bus: bus, to: "inconnu", text: "x", scope: nil, thread: nil, file: nil, session: nil) }

        // File dropped for Victor: encrypted in `envois` for his Macs (and Nina's), announced by a message carrying
        // the pointer. Bob cannot open it, and the server sees only ciphertext.
        let file = server.dir.appendingPathComponent("rapport.txt")
        try Data("contenu du rapport".utf8).write(to: file)
        _ = try nina.send(bus: bus, to: "victor", text: "le rapport", scope: nil, thread: nil, file: file.path, session: nil)
        let announce = try #require(try messages(vp, waitFor: 3).last).text
        let id = try #require(SendPointer.parse(announce))
        #expect(announce.contains("rapport.txt") && announce.contains("le rapport"))
        let got = try #require(try victor.spaceSends(bus: bus).fetch(id))
        #expect(got.content.file == Data("contenu du rapport".utf8) && got.author == "nina" && got.content.to == "victor")
        #expect(throws: AgtError.self) { try bob.spaceSends(bus: bus).fetch(id) }
        let raw = try #require(try NatsObjects(nats: Self.nats, conn: .server(server.url), bucket: SpaceChannel.sendsBucket, what: "envois").get(id))
        #expect(!String(decoding: raw, as: UTF8.self).contains("contenu du rapport"))
        try victor.spaceSends(bus: bus).delete(id)
        #expect(try victor.spaceSends(bus: bus).fetch(id) == nil)
        #expect(throws: AgtError.self) { try nina.send(bus: bus, to: "victor", text: "x", scope: nil, thread: nil, file: server.dir.path, session: nil) }

        // Victor signs a broadcast claiming to be from Nina: rejected everywhere.
        let forged = try vch.sealMessage("2026-11-24 nina>all: faux", to: "all")
        #expect(NatsCLI.run(Self.nats, ["--server", server.url, "pub", "--jetstream", "--no-templates", forged.subject,
                                        String(decoding: forged.payload, as: UTF8.self)], timeout: 10).0 == 0)
        _ = try victor.send(bus: bus, to: "all", text: "vrai", scope: nil, thread: nil, file: nil, session: nil)
        #expect(try messages(bp, waitFor: 2).map(\.text) == ["à tous", "vrai"])

        let dump = NatsCLI.run(Self.nats, ["--server", server.url, "stream", "view", "MESSAGES", "--raw"], timeout: 10).1
        #expect(!dump.contains("salut") && !dump.contains("tous"))
        _ = server
    }

    /// Room between teammates: the invitation, the acceptance, a question and a two-chunk answer make the round trip
    /// between host and guest, sealed for them alone; Bob sees nothing go by.
    @Test(.enabled(if: available, "binaires nats absents")) func roomExchangesTravelBetweenHostAndGuestOnly() throws {
        let server = try TeamKVIntegrationTests.Server()
        try Self.provision(server)
        let fx = try SpaceFixture()
        let t0 = nowMs()
        let (rp, vp, bp) = (try TeamKVIntegrationTests().database(now: t0), try TeamKVIntegrationTests().database(now: t0),
                            try TeamKVIntegrationTests().database(now: t0))
        let nina = busService(rp, Self.spaceConfig(server, identity: "nina"), fx.channel(fx.nina))
        let victor = busService(vp, Self.spaceConfig(server, identity: "victor"), fx.channel(fx.victor))
        let bob = busService(bp, Self.spaceConfig(server, identity: "bob"), fx.channel(fx.bob))
        let lock = NSLock()
        nonisolated(unsafe) var inbox: [String: [(BusEnvelope, Int64)]] = [:]
        for (name, s) in [("nina", nina), ("victor", victor), ("bob", bob)] {
            s.onIncoming = { _, _, env, ts, _ in lock.withLock { inbox[name, default: []].append((env, ts)) } }
        }
        func received(_ who: String, _ n: Int) -> [(BusEnvelope, Int64)] {
            for _ in 0..<40 where lock.withLock({ inbox[who]?.count ?? 0 }) < n { Thread.sleep(forTimeInterval: 0.25) }
            return lock.withLock { inbox[who] ?? [] }
        }
        for s in [nina, victor, bob] { s.start() }
        defer { for s in [nina, victor, bob] { s.shutdown() } }
        for _ in 0..<40 where ![nina, victor, bob].allSatisfy({ $0.currentStates().first?.status == "connecte" }) {
            Thread.sleep(forTimeInterval: 0.25)
        }
        let bus = BusConfig.spaceName(team: SpaceFixture.team)
        let invite = RoomRemote.newInvite()
        let session = (id: "aaaabbbb-anim", cwd: server.dir.path)

        // Invitation: received by Victor with its topic and the stream time.
        try rp.write { try RoomRemote.saveInvite($0, .init(id: invite, roomID: "r1", bus: bus, handle: "victor", status: .pending,
                                                           sessionTitle: nil, createdAt: t0, answeredAt: nil)) }
        _ = try nina.send(bus: bus, to: "victor", text: RoomRemote.invitationText(subject: "Schéma", owner: "nina", rounds: 2, invite: invite),
                            scope: nil, thread: nil, file: nil, session: session)
        let (inv, ts) = try #require(received("victor", 1).first)
        let parsedInv = try #require(RoomRemote.parse(inv.text))
        #expect(parsedInv.marker.verb == .invitation && RoomRemote.subject(ofInvitation: parsedInv.body) == "Schéma")
        #expect(abs(ts - nowMs()) < 60_000)
        #expect(try vp.write { try RoomRemote.receiveInvitation($0, id: invite, bus: bus, owner: inv.senderName, subject: "Schéma") })

        // Acceptance: Nina records it.
        _ = try vp.write { try RoomRemote.accept($0, id: invite, session: "sess-v", maxUSD: 2) }
        _ = try victor.send(bus: bus, to: "nina", text: RoomRemote.format("J'accepte la salle « Schéma » avec ma session « API ».", .init(invite: invite, verb: .accept)),
                            scope: nil, thread: nil, file: nil, session: nil)
        let acc = try #require(received("nina", 1).first?.0)
        let accM = try #require(RoomRemote.parse(acc.text))
        let updated = try rp.write { try RoomRemote.answer($0, invite: invite, bus: bus, from: acc.senderName, verb: accM.marker.verb, sessionTitle: "API") }
        #expect(updated?.status == .accepted)

        // Question, then an answer in two chunks stitched back together on Nina's side.
        let req = RoomRemote.newRequest()
        _ = try nina.send(bus: bus, to: "victor", text: RoomRemote.format("Ton avis ?", .init(invite: invite, verb: .question, request: req)),
                            scope: nil, thread: nil, file: nil, session: session)
        let (q, qts) = try #require(received("victor", 2).last)
        let qm = try #require(RoomRemote.parse(q.text))
        #expect(qm.body == "Ton avis ?" && qm.marker.request == req)
        #expect(try vp.read { try RoomRemote.decide($0, id: invite, bus: bus, from: q.senderName, sentAt: qts) } == .answer(session: "sess-v", maxUSD: 2))
        let answer = String(repeating: "Un paragraphe de réponse assez long pour la salle. ", count: 100)
        let parts = RoomRemote.parts(answer)
        #expect(parts.count == 2)
        for (i, part) in parts.enumerated() {
            _ = try victor.send(bus: bus, to: "nina", text: RoomRemote.format(part, .init(invite: invite, verb: .response, request: req, part: i + 1, parts: parts.count)),
                                scope: nil, thread: nil, file: nil, session: nil)
        }
        let back = received("nina", 3).dropFirst().compactMap { RoomRemote.parse($0.0.text) }
        #expect(back.map(\.marker.part) == [1, 2] && back.allSatisfy { $0.marker.request == req })
        #expect(back.map(\.body).joined(separator: " ").filter { !$0.isWhitespace } == answer.filter { !$0.isWhitespace })

        Thread.sleep(forTimeInterval: 0.5)
        #expect(lock.withLock { inbox["bob"] ?? [] }.isEmpty)
        #expect(try bp.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_messages") } == 0)
        _ = server
    }
}
