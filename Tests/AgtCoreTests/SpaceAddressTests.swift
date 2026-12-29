import AgtCore
import Foundation
import Testing

/// What the app accepts as a space address before sending the device token to it, and what it accepts to
/// write to the keychain.
@Suite struct SpaceAddressTests {
    @Test func serverAddressIsHttpsOutsideThisMac() throws {
        #expect(try Space.normalizedServer(" espace.exemple.fr/ ") == "https://espace.exemple.fr")
        #expect(try Space.normalizedServer("http://127.0.0.1:8090") == "http://127.0.0.1:8090")
        #expect(try Space.normalizedServer("http://localhost:8090/") == "http://localhost:8090")
        for refused in ["http://espace.exemple.fr", "ftp://espace.exemple.fr", "https://espace.exemple.fr/chemin", "https://",
                        "https://jean:secret@espace.exemple.fr", "https://espace.exemple.fr?x=1",
                        "https://espace.exemple.fr\nadd-generic-password -s x", "https://espace exemple.fr", "https://espace.exemple.fr\u{2028}x"] {
            #expect(throws: SpaceError.self, "\(refused.debugDescription)") { try Space.normalizedServer(refused) }
        }
    }

    @Test func natsAddressIsEncryptedOutsideThisMac() throws {
        for ok in ["tls://espace.exemple.fr:4222", "wss://espace.exemple.fr:8443", "TLS://espace.exemple.fr", "wss://espace.exemple.fr/",
                   "nats://127.0.0.1:4232", "nats://localhost:4222", "ws://127.0.0.1:4233", "nats://[::1]:4222"] {
            #expect(try Space.checkedNatsURL(ok) == ok)
        }
        #expect(try Space.checkedNatsURL("  wss://espace.exemple.fr:8443\n") == "wss://espace.exemple.fr:8443")
        // Plaintext outside this Mac: refused, tailnet included (the name does not prove the tunnel).
        for clear in ["nats://espace.exemple.fr:4222", "ws://10.0.0.5:4233", "nats://203.0.113.7:4222", "nats://espace.tailnet.ts.net:4232",
                      "nats://127.0.0.1.exemple.fr:4222", "nats://localhost.exemple.fr"] {
            #expect(throws: SpaceError.self, "\(clear)") { try Space.checkedNatsURL(clear) }
        }
        // Nothing but an address: no list, no credentials, no path, no option slipped in after a line break.
        for odd in ["", "espace.exemple.fr:4222", "http://espace.exemple.fr", "https://espace.exemple.fr", "tls://", "tls://a.exemple.fr,nats://b.exemple.fr",
                    "tls://jean:secret@espace.exemple.fr", "tls://jeton@espace.exemple.fr", "tls://espace.exemple.fr/chemin", "tls://espace.exemple.fr?x=1",
                    "tls://espace.exemple.fr\n--creds=/tmp/x", "tls://espace.exemple.fr --creds=/tmp/x", "--server=tls://espace.exemple.fr",
                    "tls://éspace.exemple.fr"] {
            #expect(throws: SpaceError.self, "\(odd.debugDescription)") { try Space.checkedNatsURL(odd) }
        }
        // The token is only sent to a checked address.
        let sentinel = URL(fileURLWithPath: "/tmp/sentinelle.creds")
        #expect(throws: SpaceError.self) { try Space.natsConn(url: "nats://espace.exemple.fr:4222", sentinel: sentinel, team: "e_abc", token: "jeton") }
        let c = try Space.natsConn(url: "wss://espace.exemple.fr:8443", sentinel: sentinel, team: "e_abc", token: "jeton")
        #expect(c.args == ["--server", "wss://espace.exemple.fr:8443", "--creds", "/tmp/sentinelle.creds"])
        #expect(c.env == ["NATS_TOKEN": "e_abc.jeton"])
    }

    @Test func keychainNamesStayOnOneLine() {
        // Refused before any call to `security`: nothing is written to the keychain by this test.
        let secrets = SpaceSecrets(service: "io.github.agentcompanion.essai-\(UUID().uuidString)")
        for account in ["invitation i_abc\ndelete-generic-password -s x https://espace.exemple.fr", "jeton\rx", "jeton\u{2028}x", "jeton\u{0}x", ""] {
            #expect(throws: SpaceError.self, "\(account.debugDescription)") { try secrets.set("valeur", for: account) }
        }
        #expect(throws: SpaceError.self) { try secrets.set("deux\nlignes", for: "jeton https://espace.exemple.fr") }
        #expect(throws: SpaceError.self) { try secrets.set("", for: "jeton https://espace.exemple.fr") }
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
