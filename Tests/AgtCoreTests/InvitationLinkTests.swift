import Foundation
import Testing
@testable import AgtCore

@Suite struct InvitationLinkTests {
    let code = InvitationSecret.generate().code

    @Test func roundTrip() throws {
        let l = InvitationLink(server: "https://equipe.acme.ts.net", invitation: "i_k3v9q2", code: code, email: "camille+essai@acme.fr",
                               team: "Acme & co", inviter: "sacha@acme.fr")
        let back = try #require(InvitationLink(text: l.url))
        #expect(back == l)
        #expect(l.url.hasPrefix("agentcompanion://rejoindre?"))
        #expect(!l.url.contains("+"))
    }

    /// Links keep the French path so earlier versions open them; the English `join` path is read as well.
    @Test func bothPathsAreAccepted() throws {
        let l = InvitationLink(server: "https://equipe.acme.ts.net", invitation: "i_a1", code: code, email: "v@acme.fr")
        #expect(l.url.hasPrefix("agentcompanion://rejoindre?"))
        let english = l.url.replacingOccurrences(of: "agentcompanion://rejoindre?", with: "agentcompanion://join?")
        #expect(InvitationLink(text: english) == l)
        #expect(InvitationLink(text: l.url.replacingOccurrences(of: "://rejoindre?", with: "://JOIN?")) == l)
    }

    @Test func foundInsideAMessage() throws {
        let l = InvitationLink(server: "https://equipe.acme.ts.net", invitation: "i_a1", code: code, email: "v@acme.fr")
        let msg = "Salut ! Voici le lien : \(l.url)\nÀ tout'"
        #expect(InvitationLink(text: msg) == l)
        #expect(InvitationLink(text: "<\(l.url)>") == l)
    }

    @Test func refusesIncompleteOrForeign() {
        #expect(InvitationLink(text: "rien ici") == nil)
        #expect(InvitationLink(text: "agentcompanion://rejoindre?serveur=https://x.ts.net&invitation=i_1&email=a@b.fr") == nil)
        #expect(InvitationLink(text: "agentcompanion://rejoindre?serveur=https://x.ts.net&invitation=i_1&code=ABC&email=a@b.fr") == nil)
        #expect(InvitationLink(text: "agentcompanion://autre?serveur=https://x.ts.net&invitation=i_1&code=\(code)&email=a@b.fr") == nil)
        // http:// is allowed only for this machine
        #expect(InvitationLink(text: "agentcompanion://rejoindre?serveur=http://evil.example&invitation=i_1&code=\(code)&email=a@b.fr") == nil)
        #expect(InvitationLink(text: "agentcompanion://rejoindre?serveur=https://x.ts.net&invitation=i/../1&code=\(code)&email=a@b.fr") == nil)
    }
}
