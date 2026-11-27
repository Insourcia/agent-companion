import AgtCore
import Foundation
import Testing

/// Ce que l'app accepte comme adresse d'un espace avant d'y envoyer le jeton d'appareil, et ce qu'elle accepte
/// d'écrire dans le trousseau.
@Suite struct EspaceAddressTests {
    @Test func serverAddressIsHttpsOutsideThisMac() throws {
        #expect(try Espace.normalizedServer(" espace.exemple.fr/ ") == "https://espace.exemple.fr")
        #expect(try Espace.normalizedServer("http://127.0.0.1:8090") == "http://127.0.0.1:8090")
        #expect(try Espace.normalizedServer("http://localhost:8090/") == "http://localhost:8090")
        for refused in ["http://espace.exemple.fr", "ftp://espace.exemple.fr", "https://espace.exemple.fr/chemin", "https://",
                        "https://jean:secret@espace.exemple.fr", "https://espace.exemple.fr?x=1",
                        "https://espace.exemple.fr\nadd-generic-password -s x", "https://espace exemple.fr", "https://espace.exemple.fr\u{2028}x"] {
            #expect(throws: EspaceError.self, "\(refused.debugDescription)") { try Espace.normalizedServer(refused) }
        }
    }

    @Test func natsAddressIsEncryptedOutsideThisMac() throws {
        for ok in ["tls://espace.exemple.fr:4222", "wss://espace.exemple.fr:8443", "TLS://espace.exemple.fr", "wss://espace.exemple.fr/",
                   "nats://127.0.0.1:4232", "nats://localhost:4222", "ws://127.0.0.1:4233", "nats://[::1]:4222"] {
            #expect(try Espace.checkedNatsURL(ok) == ok)
        }
        #expect(try Espace.checkedNatsURL("  wss://espace.exemple.fr:8443\n") == "wss://espace.exemple.fr:8443")
        // En clair hors de ce Mac : refusé, tailnet compris (le nom ne prouve pas le tunnel).
        for clear in ["nats://espace.exemple.fr:4222", "ws://10.0.0.5:4233", "nats://203.0.113.7:4222", "nats://espace.tailnet.ts.net:4232",
                      "nats://127.0.0.1.exemple.fr:4222", "nats://localhost.exemple.fr"] {
            #expect(throws: EspaceError.self, "\(clear)") { try Espace.checkedNatsURL(clear) }
        }
        // Rien d'autre qu'une adresse : ni liste, ni identifiants, ni chemin, ni option glissée derrière un saut de ligne.
        for odd in ["", "espace.exemple.fr:4222", "http://espace.exemple.fr", "https://espace.exemple.fr", "tls://", "tls://a.exemple.fr,nats://b.exemple.fr",
                    "tls://jean:secret@espace.exemple.fr", "tls://jeton@espace.exemple.fr", "tls://espace.exemple.fr/chemin", "tls://espace.exemple.fr?x=1",
                    "tls://espace.exemple.fr\n--creds=/tmp/x", "tls://espace.exemple.fr --creds=/tmp/x", "--server=tls://espace.exemple.fr",
                    "tls://éspace.exemple.fr"] {
            #expect(throws: EspaceError.self, "\(odd.debugDescription)") { try Espace.checkedNatsURL(odd) }
        }
        // Le jeton ne part que vers une adresse contrôlée.
        let sentinel = URL(fileURLWithPath: "/tmp/sentinelle.creds")
        #expect(throws: EspaceError.self) { try Espace.natsConn(url: "nats://espace.exemple.fr:4222", sentinel: sentinel, team: "e_abc", token: "jeton") }
        let c = try Espace.natsConn(url: "wss://espace.exemple.fr:8443", sentinel: sentinel, team: "e_abc", token: "jeton")
        #expect(c.args == ["--server", "wss://espace.exemple.fr:8443", "--creds", "/tmp/sentinelle.creds"])
        #expect(c.env == ["NATS_TOKEN": "e_abc.jeton"])
    }

    @Test func keychainNamesStayOnOneLine() {
        // Refusé avant tout appel à `security` : rien n'est écrit dans le trousseau par ce test.
        let secrets = EspaceSecrets(service: "io.github.agentcompanion.essai-\(UUID().uuidString)")
        for account in ["invitation i_abc\ndelete-generic-password -s x https://espace.exemple.fr", "jeton\rx", "jeton\u{2028}x", "jeton\u{0}x", ""] {
            #expect(throws: EspaceError.self, "\(account.debugDescription)") { try secrets.set("valeur", for: account) }
        }
        #expect(throws: EspaceError.self) { try secrets.set("deux\nlignes", for: "jeton https://espace.exemple.fr") }
        #expect(throws: EspaceError.self) { try secrets.set("", for: "jeton https://espace.exemple.fr") }
    }

    @Test func receivedFileIsQuarantined() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("agco-quarantaine-\(UUID().uuidString).command")
        try Data("#!/bin/sh\n".utf8).write(to: f)
        defer { try? FileManager.default.removeItem(at: f) }
        #expect(!Quarantine.isMarked(f))
        #expect(Quarantine.mark(f))
        #expect(Quarantine.isMarked(f))
        #expect(!Quarantine.mark(f.appendingPathExtension("absent")))
    }
}
