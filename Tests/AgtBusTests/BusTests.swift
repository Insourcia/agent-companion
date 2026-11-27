import AgtBus
import AgtCore
import Foundation
import GRDB
import Testing

/// Jeux d'essai synthétiques : aucun message réel du bus d'équipe.
@Suite struct BusTests {
    func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("agco-bus-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func bus(_ dir: URL) -> BusConfig {
        BusConfig(name: "essai", identity: "alice", url: "nats://127.0.0.1:1", stream: "AGENTS", marker: "", dir: dir, home: dir, local: true)
    }

    @Test func envelopeParsesSenderScopeAndMultilineText() throws {
        let e = try #require(BusEnvelope.parse("2026-11-21 bob@data#1234abcd>alice [infra]: première ligne\nseconde: ligne"))
        #expect(e.senderName == "bob")
        #expect(e.senderRepo == "data")
        #expect(e.senderTag == "1234abcd")
        #expect(e.recipient == "alice")
        #expect(e.scope == "infra")
        #expect(e.text == "première ligne\nseconde: ligne")
        #expect(e.kind == "demande")
        let b = try #require(BusEnvelope.parse("2026-11-21 17:07 carol>all: info générale"))
        #expect(b.time == "17:07" && b.senderTag == nil && b.senderRepo == nil && b.kind == "info")
        #expect(BusEnvelope.parse("texte libre sans en-tête") == nil)
        #expect(BusEnvelope.parse("2026-11-21 bob@x#1>alice: fichier déposé : « a.txt » (3 o)")?.kind == "fichier")
    }

    /// Contrat avec les scripts du bus d'équipe (`agent-bus-say.sh` et `bus_sender` d'`agent-bus-common.sh`, dépôt
    /// partagé de l'équipe), qui écrivent ces lignes, et avec le miroir Discord de l'ancien bus, dans un autre dépôt,
    /// qui les relit de son côté. Chacun a son propre décodage : un format changé d'un côté seulement
    /// ferait ignorer les messages ici, sans erreur. Les lignes sont composées comme le fait le script :
    ///   réseau   : « $(date +%Y-%m-%d) ${FROM}>${to}${SCOPE:+ [${SCOPE}]}: ${body} »
    ///   sent.log : même chose avec « %Y-%m-%d %H:%M »
    ///   FROM     : identité, puis « @dépôt » (espaces remplacés par « _ », « parent/enfant » pour un sous-module),
    ///              puis « #<8 premiers caractères de la session> », dépôt et session facultatifs
    @Test func linesWrittenByTheBusScriptsAreRecognized() throws {
        func say(_ from: String, _ to: String, _ scope: String?, _ body: String, time: String? = nil) -> String {
            "2026-11-26\(time.map { " \($0)" } ?? "") \(from)>\(to)\(scope.map { " [\($0)]" } ?? ""): \(body)"
        }
        let sub = try #require(BusEnvelope.parse(say("bob@infra/agent-bus#0c38c19a", "alice", "Data_v2.1", "voir [x]: ok")))
        #expect(sub.senderName == "bob" && sub.senderRepo == "infra/agent-bus" && sub.senderTag == "0c38c19a")
        #expect(sub.recipient == "alice" && sub.scope == "Data_v2.1" && sub.text == "voir [x]: ok")
        let spaced = try #require(BusEnvelope.parse(say("bob.martin@Mon_Projet#1234abcd", "all", nil, "a\nb")))
        #expect(spaced.senderName == "bob.martin" && spaced.senderRepo == "Mon_Projet" && spaced.kind == "info")
        #expect(spaced.text == "a\nb")
        // Sans dépôt ni session : `bus_sender` échoue et le script retombe sur l'identité seule.
        let bare = try #require(BusEnvelope.parse(say("carol", "bob", nil, "court")))
        #expect(bare.senderName == "carol" && bare.senderRepo == nil && bare.senderTag == nil)
        // `sent.log` ajoute l'heure, et une ligne y commence chaque message.
        let logged = say("alice@app#abcdef12", "bob", "infra", "suite", time: "09:41")
        #expect(BusEnvelope.parse(logged)?.time == "09:41")
        #expect(BusEnvelope.startsMessage(Substring(logged)))
        #expect(!BusEnvelope.startsMessage("suite du message précédent: sans en-tête"))
        // Ancien format, sans destinataire (« AAAA-MM-JJ auteur[ [scope]]: corps ») : le miroir le publie encore, l'app
        // l'ignore. Le changer ici est une décision, pas un effet de bord.
        #expect(BusEnvelope.parse("2026-11-26 bob [infra]: ancien format") == nil)
    }

    @Test func subOutputParserReadsHeaderThenBase64Line() throws {
        var p = SubOutputParser()
        #expect(p.feed("21:45:27 Subscribing to subject agents.> from first received message ") == nil)
        #expect(p.subscribed)
        #expect(p.feed("[#1] Received JetStream message: stream: AGENTS seq: 42 / pending: 0 / subject: agents.bob.to.alice / time: 2026-11-21 21:45:22") == nil)
        let body = "2026-11-21 bob@data#1234abcd>alice: a\n\nb"
        let fed = p.feed(Data(body.utf8).base64EncodedString())
        let m = try #require(fed)
        #expect(m.seq == 42 && m.stream == "AGENTS" && m.subject == "agents.bob.to.alice")
        #expect(m.data == body)
        #expect(p.feed("") == nil)
        // Au-delà de 999, nats sépare les milliers.
        _ = p.feed("[#2] Received JetStream message: stream: AGENTS seq: 1,000 / pending: 1,156 / subject: agents.bob.to.alice / time: 2026-11-21 21:45:23")
        #expect(p.feed(Data(body.utf8).base64EncodedString())?.seq == 1000)
    }

    @Test func configParsingIgnoresCommentsAndQuotes() {
        let kv = BusConfig.parseAssignments("""
        # commentaire
        BUS_ID="alice"
        BUS_URL="nats://h:4222"
        STREAM=AGENTS
        .claude-2=claude
        BUS_MARKER=".marque" # fin
        """)
        #expect(kv["BUS_ID"] == "alice" && kv["BUS_URL"] == "nats://h:4222" && kv["STREAM"] == "AGENTS" && kv["BUS_MARKER"] == ".marque")
        #expect(kv[".claude-2"] == nil)
    }

    @Test func logReaderJoinsContinuationLines() throws {
        let dir = tempDir()
        try "suite orpheline\n2026-11-20 bob@data#aaaa1111>alice: un\ndeux\n2026-11-21 10:00 alice@x#bbbb2222>bob: trois\n"
            .write(to: dir.appendingPathComponent("inbox.log"), atomically: true, encoding: .utf8)
        let r = BusLogReader.read(dir.appendingPathComponent("inbox.log"))
        #expect(r.count == 2)
        #expect(r[0].line == 2 && r[0].env.text == "un\ndeux")
        #expect(r[1].env.time == "10:00")
    }

    @Test func storeGroupsThreadsCountsUnreadAndFollowsClaims() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        let inbound = try #require(BusEnvelope.parse("2026-11-21 bob@data#1234abcd>alice: peux-tu vérifier ?"))
        let other = try #require(BusEnvelope.parse("2026-11-21 dan@infra#99998888>eve: pas pour moi"))
        let reply = try #require(BusEnvelope.parse("2026-11-21 alice@projet#cafe0001>bob: c'est fait"))
        let first = try pool.write { db in
            [try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 1, subject: "agents.bob.to.alice", ts: 1000, env: inbound),
             try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 1, subject: nil, ts: 1000, env: inbound),
             try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 2, subject: nil, ts: 1500, env: other)]
        }
        #expect(first == ["1234abcd", nil, nil], "nouveau, doublon, hors périmètre")
        // Les scripts lient le fil à la session qui répond : threads/<fil> contient son identifiant.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "cafe0001-0000-0000-0000-000000000000\n".write(to: dir.appendingPathComponent("threads/1234abcd"), atomically: true, encoding: .utf8)
        try BusStore.refreshClaims(pool, bus: c)
        let replyThread = try pool.write { db in
            try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 3, subject: nil, ts: 2000, env: reply)
        }
        #expect(replyThread == "1234abcd")
        let t = try #require(try pool.read { db in try Row.fetchOne(db, sql: "SELECT * FROM bus_threads WHERE thread='1234abcd'") })
        #expect(t["unread"] as Int == 1, "la réponse envoyée ne compte pas comme non lue")
        #expect(t["remote"] as String == "bob")
        #expect(t["claimed_by"] as String == "cafe0001-0000-0000-0000-000000000000")
        #expect(t["last_seq"] as Int64 == 3)
        #expect(t["subject"] as String == "peux-tu vérifier ?")
        try pool.write { try BusStore.markRead($0, bus: c, thread: nil) }
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT unread FROM bus_threads WHERE thread='1234abcd'") } == 0)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_fts WHERE bus_fts MATCH 'verifier'") } == 1)
    }

    /// Écrit `inbox.log` et, pour chaque message réservé, `claims/<décalage en octets>/sid` daté de `at`, comme le
    /// drain des scripts.
    func writeInbox(_ dir: URL, _ messages: [(text: String, session: String?, at: Int64?)]) throws {
        var data = Data()
        for m in messages {
            if let sid = m.session {
                let d = dir.appendingPathComponent("claims/\(data.count)")
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                try sid.write(to: d.appendingPathComponent("sid"), atomically: true, encoding: .utf8)
                if let at = m.at {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)],
                                                          ofItemAtPath: d.appendingPathComponent("sid").path)
                }
            }
            data.append(Data((m.text + "\n").utf8))
        }
        try data.write(to: dir.appendingPathComponent("inbox.log"))
    }

    func threads(_ pool: DatabasePool) throws -> [String: [Int64]] {
        try pool.read { db in
            var out: [String: [Int64]] = [:]
            for r in try Row.fetchAll(db, sql: "SELECT thread, seq FROM bus_messages ORDER BY seq") { out[r["thread"], default: []].append(r["seq"]) }
            return out
        }
    }

    @Test func receiptsReadTheSessionThatHeldEachMessageAtItsByteOffset() throws {
        let dir = tempDir()
        try writeInbox(dir, [
            ("2026-11-24 17:03 bob@app#aaaa1111>alice [app]: avis demandé, première ligne\nseconde ligne : é à ü", "cafe0001-0000-0000-0000-000000000000", 1_800_000_000_000),
            ("2026-11-24 bob@data#bbbb2222>alice: sans heure", nil, nil),
            ("2026-11-25 09:00 carol>alice: sans session, ignoré", nil, nil),
            ("2026-11-25 10:00 bob@data#bbbb2222>alice [data]: réponse", "feed0002-0000-0000-0000-000000000000", nil),
        ])
        let r = BusReceipts.read(bus(dir))
        #expect(r.lines.map(\.thread) == ["aaaa1111", "bbbb2222", "bbbb2222"])
        #expect(r.lines.map(\.session) == ["cafe0001-0000-0000-0000-000000000000", nil, "feed0002-0000-0000-0000-000000000000"])
        #expect(r.lines.allSatisfy { $0.sender == "bob" })
        #expect(r.lines[0].at == 1_800_000_000_000, "la réservation porte sa date")
        #expect(r.lines[1].at == nil)
        #expect(r.lastReceived(from: "bob", by: "cafe0001", at: .max) == .init(thread: "aaaa1111", at: 1_800_000_000_000))
        #expect(r.firstReceipt == r.lines[0].ts)
        #expect(BusReceipts.read(bus(tempDir())).lines.isEmpty)
    }

    /// La boîte ne note que le jour : c'est la date de la réservation qui dit ce qu'une session avait en main.
    @Test func receptionsAreDatedByTheirReservationNotByTheDayOfTheLine() {
        let day: Int64 = 1_800_000_000_000, hour: Int64 = 3_600_000, sid = "cafe0001-0000-0000-0000-000000000000"
        let r = BusReceipts(lines: [
            .init(ts: day, sender: "bob", thread: "aaaa1111", session: sid, at: day + 10 * hour),
            .init(ts: day, sender: "bob", thread: "bbbb2222", session: sid, at: day + 12 * hour),
        ])
        #expect(r.lastReceived(from: "bob", by: "cafe0001", at: day + 11 * hour)?.thread == "aaaa1111")
        #expect(r.lastReceived(from: "bob", by: "cafe0001", at: day + 13 * hour)?.thread == "bbbb2222")
        #expect(r.lastReceived(from: "bob", by: "cafe0001", at: day + hour) == nil)
        #expect(r.lastReceived(from: "bob", by: "feed0002", at: day + hour, held: ["bbbb2222"])?.thread == "bbbb2222", "fil tenu : au jour près")
        #expect(r.lastReceived(from: "carol", by: "cafe0001", at: day + 13 * hour) == nil)
        #expect(r.receivedLater(from: "bob", by: "cafe0001", after: day + 11 * hour).map(\.thread) == ["bbbb2222"])
    }

    @Test func anOutgoingMessageNeverFallsIntoAnotherSessionsThread() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String, hint: String? = nil, receipts: BusReceipts = .none) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e, hint: hint, receipts: receipts) }
        }
        // Bob mène un sujet avec la session cafe0001, qui le tient.
        #expect(try put(1, 1000, "2026-11-24 bob@app#aaaa1111>alice [app]: design system ?") == "aaaa1111")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "cafe0001-0000-0000-0000-000000000000\n".write(to: dir.appendingPathComponent("threads/aaaa1111"), atomically: true, encoding: .utf8)
        try BusStore.refreshClaims(pool, bus: c)
        #expect(try put(2, 2000, "2026-11-24 alice@app#cafe0001>bob [app]: réponse design system") == "aaaa1111")
        // Une autre session écrit à Bob sur un autre sujet : son propre fil, pas « le dernier fil de Bob ».
        #expect(try put(3, 3000, "2026-11-24 alice@data#feed0002>bob [data]: des workers en plus ?") == "feed0002bob")
        #expect(try put(4, 3500, "2026-11-24 alice@data#feed0002>bob [data]: complément") == "feed0002bob")
        // Diffusion de la même session : son fil de diffusion, distinct.
        #expect(try put(5, 3600, "2026-11-24 alice@data#feed0002>all: info") == "feed0002")
        // Bob répond depuis une autre session, que feed0002 reçoit (réservation du drain) puis à laquelle elle répond.
        #expect(try put(6, 4000, "2026-11-24 bob@data#bbbb2222>alice [data]: oui, 2000 docs par lot") == "bbbb2222")
        let receipts = BusReceipts(lines: [.init(ts: 0, sender: "bob", thread: "bbbb2222", session: "feed0002-0000-0000-0000-000000000000", at: 4500)])
        #expect(try put(7, 5000, "2026-11-24 alice@data#feed0002>bob [data]: parfait", receipts: receipts) == "bbbb2222")
        // Ses premiers messages, restés en attente, rejoignent la conversation qui leur répond.
        #expect(try threads(pool) == ["aaaa1111": [1, 2], "bbbb2222": [3, 4, 6, 7], "feed0002": [5]])
        // La suite reste dans ce fil sans autre preuve : c'est là que cette session a écrit à Bob la dernière fois.
        #expect(try put(8, 6000, "2026-11-24 alice@data#feed0002>bob: suite") == "bbbb2222")
        // Fil désigné par l'app à l'envoi : il prime, même pour une session qui ne tient rien.
        #expect(try put(9, 7000, "2026-11-24 alice@x#0ddba11>bob: réponse depuis l'app", hint: "aaaa1111") == "aaaa1111")
        #expect(try put(10, 7100, "2026-11-24 alice@x#0ddba11>bob: fil inconnu", hint: "inconnu") == "0ddba11bob",
                "indice sans fil, et le fil où elle a écrit est tenu par une autre session : un fil à elle")
        // Sans session émettrice : un fil par correspondant.
        #expect(try put(11, 8000, "2026-11-24 alice>bob: sans session") == "bob")
    }

    /// Faute de champ pour le dire, les agents citent la session à laquelle ils répondent.
    @Test func aMessageThatCitesAThreadBelongsToIt() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        #expect(BusStore.cited("↩ victor#83c191b1 « texte »") == ["83c191b1"])
        #expect(BusStore.cited("[fil 31a79d86] d'accord, voir aussi #db9830fe") == ["31a79d86", "db9830fe"])
        #expect(BusStore.cited("commit #25536b5fe, ticket #1234, file d'attente") == [])
        #expect(try put(1, 1000, "2026-11-24 bob@app#aaaa1111>alice: demande A") == "aaaa1111")
        #expect(try put(2, 2000, "2026-11-24 carol@app#cccc3333>alice: demande de Carol") == "cccc3333")
        // Une session qui n'a rien reçu répond en citant le fil : elle y entre. Le fil d'un autre correspondant, non.
        #expect(try put(3, 3000, "2026-11-24 alice@x#0ddba11e>bob: Re #aaaa1111 : voici") == "aaaa1111")
        #expect(try put(4, 3500, "2026-11-24 alice@x#0ddba11e>bob: à propos de #cccc3333") == "aaaa1111", "pas un fil de Bob : la suite de la session")
        // Le correspondant cite une session de ce poste : la question qui attendait rejoint sa réponse.
        #expect(try put(5, 4000, "2026-11-24 alice@data#feed0002>bob [data]: question") == "feed0002bob")
        #expect(try put(6, 5000, "2026-11-24 bob@infra#bbbb2222>alice [infra]: [fil feed0002] réponse") == "bbbb2222")
        #expect(try threads(pool) == ["aaaa1111": [1, 3, 4], "cccc3333": [2], "bbbb2222": [5, 6]])
    }

    /// Un sujet nommé en tête de message se suit d'une session à l'autre.
    @Test func aNamedSubjectIsFollowedAcrossSessions() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        #expect(BusStore.label("  [landing-hero] ton avis ?") == "landing-hero")
        #expect(BusStore.label("[info] rien à faire") == nil)
        #expect(BusStore.label("[data] promotion à 16:30") == nil, "un mot seul dit le domaine, pas le sujet")
        #expect(BusStore.label("[fil 31a79d86] d'accord") == nil)
        #expect(BusStore.label("un texte [landing-hero] au milieu") == nil)
        #expect(try put(1, 1000, "2026-11-24 alice@l#feed0002>bob: [landing-hero] ton avis sur le titre ?") == "feed0002bob")
        #expect(try put(2, 1500, "2026-11-24 alice@d#dead0003>bob: [promotion-prod] autre sujet") == "dead0003bob")
        // Bob répond depuis une session quelconque en reprenant le sujet : la question le rejoint, l'autre non.
        #expect(try put(3, 2000, "2026-11-24 bob@l#bbbb2222>alice: [landing-hero] je préfère attendre") == "bbbb2222")
        #expect(try threads(pool) == ["bbbb2222": [1, 3], "dead0003bob": [2]])
        // Une autre session de ce poste reprend le sujet : même fil. Sans sujet nommé, elle a son fil.
        #expect(try put(4, 3000, "2026-11-24 alice@l#0ddba11e>bob: [landing-hero] entendu, on attend") == "bbbb2222")
        #expect(try put(5, 3500, "2026-11-24 alice@l#0ddba11f>bob: tout autre chose") == "0ddba11fbob")
    }

    /// Le fil qu'une session de ce poste ouvre porte son étiquette et le nom du correspondant : l'app le reconnaît à
    /// son nom, et ne le confond pas avec celui d'une session du correspondant.
    @Test func aThreadOpenedByALocalSessionIsRecognisedByItsName() {
        #expect(BusThreads.own(tag: "cafe0001", remote: "bob") == "cafe0001bob")
        #expect(BusThreads.own(tag: "cafe0001", remote: "zoé.k") == "cafe0001zok")
        #expect(BusThreads.ownTag("cafe0001bob", remote: "bob") == "cafe0001")
        #expect(BusThreads.ownTag("cafe0001", remote: "bob") == nil, "fil d'une session du correspondant")
        #expect(BusThreads.ownTag("cafe0001bob", remote: "alice") == nil)
    }

    /// Une demande de fusion nommée en ouverture vaut sujet ; citée plus loin, elle ne dit rien.
    @Test func aMergeRequestNamedInTheOpeningIsASubject() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        let filler = String(repeating: "contexte ", count: 20)
        #expect(BusStore.subjects("Re !45 / app!2036 : OK sur le fond") == ["!45", "!2036"])
        #expect(BusStore.subjects("Re promotion : \(filler)(a) data!530 a été mergée") == [])
        let now = nowMs(), sid = "cafe0001-0000-0000-0000-000000000000"
        // La demande nomme ses demandes de fusion loin dans le texte ; une autre conversation suit.
        #expect(try put(1, now - 60_000, "2026-11-24 bob@app#aaaa1111>alice: Demande de relecture. \(filler)Les deux : app!2036 et data!45.") == "aaaa1111")
        #expect(try put(2, now - 50_000, "2026-11-24 bob@app#bbbb2222>alice: autre chose") == "bbbb2222")
        // Une session qui n'a rien reçu répond en nommant les demandes de fusion : c'est le fil de la demande.
        #expect(try put(3, now - 2000, "2026-11-24 alice@app#cafe0001>bob: Re !45 / !2036 : OK sur le fond") == "aaaa1111")
        // Citée au passage, une demande de fusion ne range rien.
        #expect(try put(4, now - 1500, "2026-11-24 alice@app#0ddba11e>bob: Point du soir. \(filler)Au passage, data!45 est mergée.") == "0ddba11ebob")
        // La liaison du script ne connaît que le dernier message reçu : elle ne sort pas le message de son sujet.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "\(sid)\n".write(to: dir.appendingPathComponent("threads/bbbb2222"), atomically: true, encoding: .utf8)
        #expect(try BusStore.refreshClaims(pool, bus: c))
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 3) == nil)
        #expect(try threads(pool) == ["aaaa1111": [1, 3], "bbbb2222": [2], "0ddba11ebob": [4]])
    }

    /// Le script publie puis lie le fil qu'il a retenu : cette liaison, datée de l'envoi, l'emporte sur le calcul de l'app.
    @Test func theBindingWrittenAtSendTimeNamesTheThread() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String, receipts: BusReceipts = .none) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e, receipts: receipts) }
        }
        let now = nowMs(), sid = "cafe0001-0000-0000-0000-000000000000"
        #expect(try put(1, now - 60_000, "2026-11-24 bob@app#aaaa1111>alice: sujet A") == "aaaa1111")
        #expect(try put(2, now - 50_000, "2026-11-24 bob@app#bbbb2222>alice: sujet B") == "bbbb2222")
        // La session a eu les deux en main, B en dernier, mais elle répond à A avec --thread.
        let receipts = BusReceipts(lines: [
            .init(ts: 0, sender: "bob", thread: "aaaa1111", session: sid, at: now - 55_000),
            .init(ts: 0, sender: "bob", thread: "bbbb2222", session: sid, at: now - 45_000),
        ])
        #expect(try put(3, now - 1000, "2026-11-24 alice@app#cafe0001>bob: réponse à A", receipts: receipts) == "bbbb2222")
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 3) == nil, "pas encore de liaison")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "\(sid)\n".write(to: dir.appendingPathComponent("threads/aaaa1111"), atomically: true, encoding: .utf8)
        #expect(try BusStore.refreshClaims(pool, bus: c))
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 3) == "aaaa1111")
        #expect(try threads(pool) == ["aaaa1111": [1, 3], "bbbb2222": [2]])
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 3) == nil, "déjà en place")
        // Un message qui cite son fil n'en bouge pas, et une liaison ancienne ne déplace rien.
        #expect(try put(4, now - 500, "2026-11-24 alice@app#cafe0001>bob: Re #bbbb2222 : et pour B") == "bbbb2222")
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 4) == nil)
        #expect(try put(5, now - 30_000_000, "2026-11-24 alice@app#cafe0001>bob: vieux message") == "aaaa1111", "le fil qu'elle tient")
        try "\(sid)\n".write(to: dir.appendingPathComponent("threads/bbbb2222"), atomically: true, encoding: .utf8)
        #expect(try BusStore.refreshClaims(pool, bus: c))
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 5) == nil)
    }

    /// Question, réponse, et rien d'autre : la question rejoint la réponse dès que sa session l'a eue en main.
    @Test func aPendingQuestionJoinsTheAnswerItsSessionReceived() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        let now = nowMs(), week = now - 7 * 86_400_000
        #expect(try put(1, now - 600_000, "2026-11-24 alice@data#feed0002>bob [data]: question") == "feed0002bob")
        #expect(try put(2, now - 500_000, "2026-11-24 alice@infra#dead0003>bob [infra]: autre question") == "dead0003bob")
        #expect(try put(3, now - 300_000, "2026-11-24 bob@data#bbbb2222>alice [data]: réponse") == "bbbb2222")
        #expect(try BusStore.adoptAnswered(pool, bus: c, since: week) == 0, "personne ne l'a encore eue en main")
        // Les deux sessions l'ont en main à tour de rôle : seule celle dont la portée concorde y voit sa réponse.
        try writeInbox(dir, [("2026-11-24 bob@data#bbbb2222>alice [data]: réponse", "dead0003-0000-0000-0000-000000000000", now - 200_000)])
        #expect(try BusStore.adoptAnswered(pool, bus: c, since: week) == 0, "portée contraire")
        try writeInbox(dir, [("2026-11-24 bob@data#bbbb2222>alice [data]: réponse", "feed0002-0000-0000-0000-000000000000", now - 200_000)])
        #expect(try BusStore.adoptAnswered(pool, bus: c, since: week) == 1)
        #expect(try threads(pool) == ["bbbb2222": [1, 3], "dead0003bob": [2]])
        #expect(try BusStore.adoptAnswered(pool, bus: c, since: week) == 0)
    }

    @Test func pendingMessagesOnlyJoinAThreadThatAnswersThem() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        let now = nowMs()
        #expect(try put(1, now - 600_000, "2026-11-24 bob@app#aaaa1111>alice [app]: ancien sujet") == "aaaa1111")
        #expect(try put(2, now - 500_000, "2026-11-24 alice@data#feed0002>bob [data]: question sans rapport") == "feed0002bob")
        // La session prend le fil d'un autre sujet (liaison ancienne de dix minutes) : sa question n'y entre pas,
        // rien n'y est arrivé depuis, et les portées diffèrent.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("threads/aaaa1111")
        try "feed0002-0000-0000-0000-000000000000\n".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(now - 100_000) / 1000)], ofItemAtPath: f.path)
        try BusStore.refreshClaims(pool, bus: c)
        #expect(try threads(pool) == ["aaaa1111": [1], "feed0002bob": [2]])
        // Une réponse envoyée avec --thread par une session qui n'a rien reçu : rangée à part le temps que le script
        // lie le fil, puis remise dans ce fil (la liaison date de l'envoi).
        #expect(try put(3, now - 50_000, "2026-11-24 bob@infra#cccc3333>alice: autre fil") == "cccc3333")
        #expect(try put(4, now - 1000, "2026-11-24 alice@x#0ddba11e>bob: réponse à l'autre sujet") == "0ddba11ebob")
        try "0ddba11e-0000-0000-0000-000000000000\n".write(to: dir.appendingPathComponent("threads/cccc3333"), atomically: true, encoding: .utf8)
        try BusStore.refreshClaims(pool, bus: c)
        #expect(try threads(pool) == ["aaaa1111": [1], "feed0002bob": [2], "cccc3333": [3, 4]])
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_threads WHERE thread='0ddba11ebob'") } == 0, "le fil vidé disparaît")
    }

    @Test func refilingOnlyMovesWhatIsProvenMisfiled() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        // Base telle que l'ancienne règle l'a laissée : ce qui part vers Bob est dans son dernier fil.
        let rows: [(Int64, Int64, String, String, String, String?, String?)] = [
            (1, 1_000_000, "bob@app#aaaa1111", "alice", "aaaa1111", "app", nil),
            (2, 2_000_000, "alice@app#cafe0001", "bob", "aaaa1111", "app", nil),      // vraie réponse : sa session avait le fil en main
            (3, 3_000_000, "alice@infra#dead0003", "bob", "aaaa1111", nil, nil),      // intrus, jamais de réponse
            (4, 4_000_000, "alice@data#feed0002", "bob", "aaaa1111", "data", nil),    // intrus, Bob lui répondra en bbbb2222
            (5, 5_000_000, "bob@data#bbbb2222", "alice", "bbbb2222", "data", nil),
            (6, 4_500_000, "alice@data#feed0002", "bob", "aaaa1111", "data", nil),    // complément, mal rangé lui aussi
            (7, 500_000, "alice@old#01d00000", "bob", "aaaa1111", nil, nil),          // avant toute réservation : laissé
            (8, 6_500_000, "bob@x#cccc3333", "alice", "cccc3333", nil, nil),
            (9, 7_000_000, "alice@x#0ddba11e", "bob", "cccc3333", nil, nil),          // fil que personne n'a eu en main : aucune preuve, laissé
            (10, 7_500_000, "alice@l#1abe1000", "bob", "aaaa1111", nil, "[landing-hero] ton avis ?"),   // intrus, sujet nommé
            (11, 8_000_000, "bob@l#dddd4444", "alice", "dddd4444", nil, "[landing-hero] je préfère attendre"),
            (12, 8_500_000, "alice@z#5eed0005", "bob", "aaaa1111", nil, "Re #cccc3333 : vu"),   // cite un autre fil
        ]
        try pool.write { db in
            for r in rows {
                try db.execute(sql: "INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, kind, ts, text, scope) VALUES(?,?,?,?,?,?,?,?,?,?)",
                               arguments: [c.name, "AGENTS", r.0, r.2, r.3, r.4, "demande", r.1, r.6 ?? "message \(r.0)", r.5])
            }
            for t in ["aaaa1111", "bbbb2222", "cccc3333", "dddd4444"] {
                try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread, remote, last_read_seq) VALUES(?,?,?,0)", arguments: [c.name, t, "bob"])
                try BusStore.rebuild(db, bus: c, thread: t)
            }
        }
        let receipts = BusReceipts(lines: [
            .init(ts: 1_000_000, sender: "bob", thread: "aaaa1111", session: "cafe0001-0000-0000-0000-000000000000", at: 1_500_000),
            .init(ts: 1_000_000, sender: "bob", thread: "bbbb2222", session: "feed0002-0000-0000-0000-000000000000", at: 5_500_000),
            .init(ts: 1_000_000, sender: "bob", thread: "cccc3333", session: nil),
            // La conversation aaaa1111 se poursuit avec la même session après tous ces messages.
            .init(ts: 1_000_000, sender: "bob", thread: "aaaa1111", session: "cafe0001-0000-0000-0000-000000000000", at: 9_000_000),
        ])
        let plan = try pool.read { try BusStore.refilePlan($0, bus: c, receipts: receipts) }
        #expect(plan.map { "\($0.seq):\($0.from)>\($0.to)" } == [
            "3:aaaa1111>dead0003bob", "4:aaaa1111>bbbb2222", "6:aaaa1111>bbbb2222", "10:aaaa1111>dddd4444", "12:aaaa1111>cccc3333",
        ])
        #expect(plan.map(\.why) == [.unfiled, .answered, .answered, .subject, .cited])
        try pool.write { try BusStore.refile($0, bus: c, receipts: receipts) }
        #expect(try threads(pool) == ["aaaa1111": [1, 2, 7], "bbbb2222": [4, 5, 6], "cccc3333": [8, 9, 12], "dddd4444": [10, 11], "dead0003bob": [3]])
        #expect(try pool.read { try String.fetchOne($0, sql: "SELECT remote FROM bus_threads WHERE thread='dead0003bob'") } == "bob")
        #expect(try pool.read { try BusStore.refilePlan($0, bus: c, receipts: receipts) }.isEmpty, "rejouer ne déplace plus rien")
        #expect(try pool.read { try BusStore.refilePlan($0, bus: c, receipts: .none) }.isEmpty, "sans réservation, rien n'est touché")
    }

    @Test func coldStartLogsGiveWayToStream() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        // Le drain a réservé le message de Bob pour la session qui lui répond.
        let claimed = try #require(ISO8601DateFormatter().date(from: "2026-11-21T08:00:00Z"))
        try writeInbox(dir, [("2026-11-21 bob@data#1234abcd>alice: depuis le journal", "cafe0001-0000-0000-0000-000000000000",
                              Int64(claimed.timeIntervalSince1970 * 1000))])
        try "2026-11-21 10:00 alice@p#cafe0001>bob: réponse notée\n".write(to: dir.appendingPathComponent("sent.log"), atomically: true, encoding: .utf8)
        #expect(try pool.write { try BusStore.importLogs($0, bus: c) } == 2)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(DISTINCT thread) FROM bus_messages") } == 1)
        #expect(try pool.read { try BusStore.nextSeq($0, bus: c) } == nil)
        let env = try #require(BusEnvelope.parse("2026-11-21 bob@data#1234abcd>alice: depuis le journal"))
        try pool.write { db in
            try BusStore.dropLogRows(db, bus: c)
            try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 7, subject: nil, ts: 5000, env: env)
        }
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_messages") } == 1)
        #expect(try pool.read { try BusStore.nextSeq($0, bus: c) } == 8)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_fts WHERE bus_fts MATCH 'journal'") } == 1)
    }

    /// Une session qui a seulement relevé un message d'un fil où une autre session de ce poste mène la conversation
    /// n'y range pas son information sur un autre sujet. Sortie à la main, une suite quitte le fil.
    @Test func aSessionThatOnlyPickedUpAMessageDoesNotTakeAnotherSessionsThread() throws {
        let dir = tempDir(), c = bus(dir)
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        func put(_ seq: Int64, _ ts: Int64, _ text: String, receipts: BusReceipts = .none) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e, receipts: receipts) }
        }
        #expect(try put(1, 1000, "2026-11-27 bob@data#aaaa1111>alice: migration demain ?") == "aaaa1111")
        #expect(try put(2, 2000, "2026-11-27 alice@data#dead0001>bob: Re #aaaa1111 oui à 9 h 30") == "aaaa1111")
        #expect(try put(3, 3000, "2026-11-27 bob@data#aaaa1111>alice: noté") == "aaaa1111")
        // La seconde session d'Alice relève le dernier message de Bob, puis lui écrit sur autre chose.
        let receipts = BusReceipts(lines: [.init(ts: 0, sender: "bob", thread: "aaaa1111", session: "cafe0001-0000-0000-0000-000000000000", at: 3500)])
        #expect(try put(4, 4000, "2026-11-27 alice@data#cafe0001>bob: la doc est en ligne", receipts: receipts) == "cafe0001bob")
        // Sortie à la main d'un message mal rangé.
        #expect(try put(5, 5000, "2026-11-27 alice@data#dead0001>bob: Re #aaaa1111 autre sujet") == "aaaa1111")
        let to = try pool.write { try BusStore.detach($0, bus: c, stream: "AGENTS", seq: 5) }
        #expect(try threads(pool)["aaaa1111"] == [1, 2, 3])
        #expect(try threads(pool)[to] == [5])
        #expect(throws: BusStoreError.self) { try pool.write { try BusStore.detach($0, bus: c, stream: "AGENTS", seq: 1) } }
    }
}
