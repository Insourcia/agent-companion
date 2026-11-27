@testable import AgtCore
import Foundation
import Testing

@Suite struct EnvoiTests {
    @Test func knownSecretsAreMaskedAndJSONStaysValid() throws {
        let token = "glpat-" + String(repeating: "Ab3", count: 7)
        let line = #"{"type":"user","message":{"content":"export GITLAB_TOKEN=\"\#(token)\" puis password: hunter2hunter2"},"cwd":"/x"}"#
        let r = SecretScan.scanJSONL(Data((line + "\n" + #"{"ok":true}"#).utf8))
        let out = String(decoding: r.data, as: UTF8.self)
        #expect(!out.contains(token) && !out.contains("hunter2hunter2"))
        #expect(r.masked.map(\.kind).contains("jeton GitLab") && r.masked.map(\.kind).contains("mot de passe ou clé"))
        #expect(r.masked.allSatisfy { !$0.excerpt.contains(token) })
        for l in out.split(separator: "\n") { #expect(SecretScan.isJSON(String(l))) }

        let key = "-----BEGIN OPENSSH PRIVATE KEY-----\\nb3BlbnNzaC1rZXk\\n-----END OPENSSH PRIVATE KEY-----"
        let r2 = SecretScan.scanJSONL(Data(#"{"t":"\#(key)"}"#.utf8))
        #expect(String(decoding: r2.data, as: UTF8.self) == #"{"t":"<secret>"}"#)

        let url = SecretScan.scan("git clone https://oauth2:s3cr3tvalue@gitlab.com/a/b.git")
        #expect(url.text == "git clone https://oauth2:<secret>@gitlab.com/a/b.git")
    }

    @Test func randomLookingStringsAreFlaggedNotOrdinaryIDs() {
        let random = "Zq7Lp2Vx9Rk4Tm8Wn3Bc6Hd1Fg5Js0Ya"
        let text = "clé \(random) ; outil toolu_01ABCdefGHIjklMNOpqrSTUvwx ; commit 4f9c2e1a7b3d5f6e8a9b0c1d2e3f4a5b6c7d8e9f ; uuid aaaaaaaa-1111-4111-8111-111111111111"
        let r = SecretScan.scan(text)
        #expect(r.doubtful.count == 1 && r.doubtful[0].excerpt.contains("Zq7L…(32 car.)") && !r.doubtful[0].excerpt.contains(random))
        #expect(r.text == text)
        #expect(!SecretScan.scan(text, maskDoubtful: true).text.contains(random))
        // Une image en base64 n'est pas une chaîne douteuse.
        #expect(SecretScan.scan(String(repeating: "iVBORw0KGgoAAAANSUhEUgAA", count: 200)).doubtful.isEmpty)
    }

    @Test func remapStopsAtPathBoundaries() {
        let data = Data(#"{"cwd":"/Users/v/proj","f":"/Users/v/proj/a.swift","o":"/Users/v/project2/b"}"#.utf8)
        let out = String(decoding: EnvoiRemap.apply(data, from: "/Users/v/proj", to: "/Users/r/Code/proj"), as: UTF8.self)
        #expect(out == #"{"cwd":"/Users/r/Code/proj","f":"/Users/r/Code/proj/a.swift","o":"/Users/v/project2/b"}"#)
    }

    @Test func onlyOrdinaryRemotesAreCloned() throws {
        for ok in ["https://gitlab.com/acme/app.git", "ssh://git@gitlab.com:22/acme/app.git", "git@gitlab.com:acme/app.git",
                   "git@github.com:acme/app", "HTTPS://gitlab.com/acme/app"] {
            #expect(Git.cloneable(ok), "\(ok)")
        }
        // Une commande, un chemin de ce Mac, un transport en clair, une option : rien de tout cela ne se clone.
        for refused in ["ext::sh -c 'touch /tmp/x'", "ext::sh", "file:///Users/v/proj", "/Users/v/proj", "../proj", "http://gitlab.com/a/b.git",
                        "git://gitlab.com/a/b.git", "--upload-pack=touch /tmp/x", "-oProxyCommand=x", "ssh://-oProxyCommand=x/a", "ssh://-x@gitlab.com/a",
                        "git@-oProxyCommand=x:a/b", "git@gitlab.com:-a/b", "https://gitlab.com/a/b.git\n--upload-pack=x", "https://gitlab.com/a b", "",
                        "gitlab.com:a/b", "https://"] {
            #expect(!Git.cloneable(refused), "\(refused.debugDescription)")
        }
        // Refusé avant tout appel à git : rien n'est créé.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-clone-\(UUID().uuidString)").path
        #expect(throws: AgtError.self) { try Git.clone("ext::sh -c 'touch \(dir).preuve'", to: dir) }
        #expect(!FileManager.default.fileExists(atPath: dir) && !FileManager.default.fileExists(atPath: dir + ".preuve"))

        for ok in ["main", "feature/espace-v2", "fix/été", "v1.2-rc.1", "a@b"] { #expect(Git.safeBranch(ok), "\(ok)") }
        for refused in ["", "-b", "--orphan", "a..b", "a b", "a\nb", "a:b", "a~1", "a^", "a@{u}", "/a", "a/", "a//b", "a.lock", "a.", "a*", "a?", "a[", "a\\b"] {
            #expect(!Git.safeBranch(refused), "\(refused.debugDescription)")
        }
        // Une branche au nom d'option n'atteint pas git.
        #expect(Git.checkout(branch: "--orphan", remote: "origin", commit: nil, in: "/tmp") == ["nom de branche refusé : la récupérer soi-même"])
    }

    @Test func remotesCompareAcrossSpellings() {
        let forms = ["git@gitlab.com:Mon.Groupe/agent-companion.git", "https://gitlab.com/mon.groupe/agent-companion",
                     "https://oauth2:glpat-xyz@gitlab.com/mon.groupe/agent-companion.git", "ssh://git@gitlab.com:22/mon.groupe/agent-companion.git/"]
        #expect(Set(forms.map(Git.normalizedRemote)) == ["gitlab.com/mon.groupe/agent-companion"])
        #expect(Git.stripCredentials("https://oauth2:tok@gitlab.com/a/b.git") == "https://gitlab.com/a/b.git")
        #expect(Git.stripCredentials("git@gitlab.com:a/b.git") == "git@gitlab.com:a/b.git")
        #expect(Git.stripCredentials("https://gitlab.com/a@b/c") == "https://gitlab.com/a@b/c")
        // Un échec d'identifiants se lit en une ligne, sans le bruit de l'assistant d'identifiants.
        let noisy = "git: 'credential-manager' is not a git command.\nfatal: could not read Username for 'https://gitlab.com': terminal prompts disabled"
        #expect(Git.reason(noisy) == "accès au dépôt refusé sans identifiants enregistrés (fatal: could not read Username for 'https://gitlab.com': terminal prompts disabled)")
        #expect(Git.reason("warning: x\nerror: pathspec 'y' did not match\n") == "error: pathspec 'y' did not match")
    }

    @Test func pointerAndPacketRoundTrip() throws {
        let id = EnvoiPointer.newID()
        #expect(EnvoiPointer.parse("session « x » à reprendre (1 Mo) · envoi:\(id)") == id)
        #expect(EnvoiPointer.parse("envoi:1234") == nil)

        let c = EnvoiContent(kind: .fichier, to: "victor", name: "a.txt", note: "voilà", at: 5, file: Data(repeating: 7, count: 10_000))
        #expect(try EnvoiContent.unpacked(try c.packed()) == c)

        let m = DirectSealed(ep: 1, dev: "a", id: "0f0f", t: 5, dest: ["b": "x"], c: "", morceaux: 3, condensat: "h", s: "sig")
        let chunks = [Data(repeating: 1, count: 116), Data(repeating: 2, count: 116), Data(repeating: 3, count: 40)]
        let packet = try EnvoiPacket.encode(manifest: m, chunkSize: 100, chunks: chunks)
        let back = try EnvoiPacket.decode(packet)
        #expect(back.manifest == m && back.chunks == chunks)
        #expect(throws: (any Error).self) { try EnvoiPacket.decode(packet.dropLast(30)) }
        #expect(throws: (any Error).self) { try EnvoiPacket.decode(Data("AGCOENV1xxxx".utf8)) }
    }
}
