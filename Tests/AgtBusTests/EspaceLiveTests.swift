@testable import AgtBus
@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Cartes et messages par le vrai chemin de l'espace (compose de `deploy/`, `MAIL=journal`) : client `nats` avec la
/// sentinelle et le jeton d'appareil, auth callout, compte NATS de l'équipe, seau `cartes` et flux `MESSAGES` créés
/// par le serveur. Lancé seulement avec `AGCO_ESPACE_ESSAI=<projet compose>`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGCO_ESPACE_ESSAI"] != nil && TeamKVIntegrationTests.available))
struct EspaceLiveTests {
    let project = ProcessInfo.processInfo.environment["AGCO_ESPACE_ESSAI"] ?? ""
    let url = ProcessInfo.processInfo.environment["AGCO_ESPACE_URL"] ?? "http://127.0.0.1:8090"
    let deployDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("deploy").path
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-espace-live-\(UUID().uuidString)", isDirectory: true)

    struct Mac {
        let client: EspaceTeamClient
        let sentinel: URL
        let natsURL: String
        func config(team: String, handle: String) throws -> BusConfig {
            let link = EspaceLink(server: client.server, team: team, teamName: "Essai", conn: try Espace.natsConn(url: natsURL, sentinel: sentinel, team: team, token: client.token))
            return BusConfig(name: BusConfig.espaceName(team: team), identity: handle, url: natsURL, stream: "MESSAGES", marker: "",
                             dir: sentinel.deletingLastPathComponent(), home: sentinel.deletingLastPathComponent(), local: false, espace: link)
        }
    }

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

    func login(_ email: String, name: String) throws -> Mac {
        let marker = "à \(email) : Code de connexion"
        let seen = logs().components(separatedBy: marker).count - 1
        let c = EspaceClient(server: url)
        try c.askCode(email: email)
        var code: String?
        for _ in 0..<20 where code == nil {
            let parts = logs().components(separatedBy: marker).dropFirst()
            if parts.count > seen, let last = parts.last, let r = last.range(of: #"Votre code de connexion à [^:]+: (\d{6})"#, options: .regularExpression) {
                code = String(last[r].suffix(6))
            } else {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        let keys = try DeviceKeys.generate(preferEnclave: false)
        let v = try c.verify(email: email, code: try #require(code), deviceName: name, keys: keys)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sentinel = dir.appendingPathComponent("\(v.deviceID).creds")
        try Data(v.sentinel.utf8).write(to: sentinel)
        return Mac(client: EspaceTeamClient(server: url, token: v.token, accountID: v.accountID, email: email, deviceID: v.deviceID, keys: keys, store: MemoryEspaceStore()),
                   sentinel: sentinel, natsURL: v.natsURL)
    }

    @Test func cardsAndMessagesThroughTheTeamAccount() throws {
        // Le propriétaire de l'instance d'essai (`PROPRIETAIRE`), seul à créer des équipes. Un code par adresse et par
        // minute : ne pas lancer cet essai en même temps que `EspaceIntegrationTests`.
        let ninaEmail = "essai@exemple.fr"
        let nina = try login(ninaEmail, name: "Mac de Nina")
        let team = try EspaceClient(server: url).createTeam(name: "Essai bus", token: nina.client.token).id
        _ = try nina.client.createRegistry(team)
        let victorEmail = "victor.\(Int.random(in: 100_000...999_999))@exemple.fr"
        let inv = try nina.client.invite(team, email: victorEmail)
        let victor = try login(victorEmail, name: "Mac de Victor")
        try victor.client.join(invitation: inv.id, code: inv.code)
        try nina.client.approve(team, invitation: inv.id)

        let rch = EspaceChannel(client: nina.client, team: team), vch = EspaceChannel(client: victor.client, team: team)
        let rh = try rch.myHandle(), vh = try vch.myHandle()
        #expect(rh == EspaceHandles.base(ninaEmail) && vh == EspaceHandles.base(victorEmail))
        let rc = try nina.config(team: team, handle: rh), vc = try victor.config(team: team, handle: vh)
        let nats = TeamKVIntegrationTests.binary("nats")!

        // Cartes : le seau du serveur, par le compte NATS de l'équipe.
        let rk = EspaceKV(nats: nats, conn: rc.conn, channel: rch), vk = EspaceKV(nats: nats, conn: vc.conn, channel: vch)
        #expect(rk.bucketState().exists)
        try rk.put("\(rh).s1", Data(#"{"sujet":"même sujet"}"#.utf8))
        #expect(try vk.all().contains { $0.key == "\(rh).s1" && $0.value == #"{"sujet":"même sujet"}"# })
        #expect(vk.checkAccess(identity: vh).cleaned)

        // Messages : flux MESSAGES, lecteurs `nats sub --stream` des deux côtés.
        let t0 = nowMs()
        let (rp, vp) = (try TeamKVIntegrationTests().database(now: t0), try TeamKVIntegrationTests().database(now: t0))
        func service(_ pool: DatabasePool, _ c: BusConfig, _ ch: EspaceChannel) -> BusService {
            let svc = BusService(db: pool, supportDir: dir, helpersDir: nil, teamHome: dir)
            svc.espaceConfigs = { [c] }
            svc.espaceChannel = { _ in ch }
            return svc
        }
        let rs = service(rp, rc, rch), vs = service(vp, vc, vch)
        rs.start(); vs.start()
        defer { rs.shutdown(); vs.shutdown() }
        for _ in 0..<60 where !([rs, vs].allSatisfy { $0.currentStates().first?.status == "connecte" }) { Thread.sleep(forTimeInterval: 0.25) }
        #expect(vs.currentStates().first?.status == "connecte")
        _ = try rs.send(bus: rc.name, to: vh, text: "salut par l'espace", scope: nil, thread: nil, file: nil, session: nil)
        _ = try vs.send(bus: vc.name, to: "all", text: "bonjour l'équipe", scope: nil, thread: nil, file: nil, session: nil)
        var got: [String] = []
        for _ in 0..<40 where got.count < 2 {
            got = try vp.read { try String.fetchAll($0, sql: "SELECT text FROM bus_messages ORDER BY seq") }
            Thread.sleep(forTimeInterval: 0.25)
        }
        #expect(got == ["salut par l'espace", "bonjour l'équipe"])
        #expect(try rp.read { try String.fetchAll($0, sql: "SELECT sender FROM bus_messages ORDER BY seq") } == [rh, vh])

        // Kit : objets du seau `kit` créé par le serveur avec l'équipe. Nina (admin) publie, Victor propose, Nina accepte.
        let rkit = EspaceKit(nats: nats, conn: rc.conn, channel: rch), vkit = EspaceKit(nats: nats, conn: vc.conn, channel: vch)
        #expect(try vkit.current() == nil)
        let v1 = try rkit.publish(KitBundle(note: "essai", claudeMd: "Répondre en français.", settings: ["env": ["EQUIPE": "essai"]]))
        #expect(try vkit.current() == v1)
        #expect(throws: AgtError.self) { try vkit.publish(v1) }
        let prop = try vkit.propose(KitBundle(claudeMd: "Répondre en français. Toujours trash."), note: "trash")
        #expect(try rkit.proposals().map(\.by) == [vh])
        #expect(try rkit.accept(prop.id).version == 2)
        #expect(try vkit.current()?.claudeMd == "Répondre en français. Toujours trash." && vkit.proposals().isEmpty)
    }
}
