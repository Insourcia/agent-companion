@testable import AgtCore
import Foundation
import Testing

/// Cleaning session text before it goes to a model or a third party (`Outbound`), and named patterns of `Diagnostic.redact`.
@Suite struct OutboundTests {
    @Test func plainTextIsUntouched() {
        #expect(Outbound.stripTags("rien à retirer") == "rien à retirer")
        #expect(Outbound.stripTags("a < b et <div>html</div>") == "a < b et <div>html</div>")
    }

    @Test func blocksAreRemoved() {
        #expect(Outbound.stripTags("avant <private>mon mot de passe</private> après") == "avant  après")
        #expect(Outbound.stripTags("x<system-reminder>\nrappel\n</system-reminder>y") == "xy")
        #expect(Outbound.stripTags("<persisted-output>Output too large…</persisted-output>reste") == "reste")
        #expect(Outbound.stripTags("a<private >b</private >c") == "ac", "blancs avant le >")
    }

    @Test func nestedBlocks() {
        #expect(Outbound.stripTags("a<private>b<system-reminder>c</system-reminder>d</private>e") == "ae")
        #expect(Outbound.stripTags("a<private>b<private>c</private>d</private>e") == "ae", "même nom imbriqué")
        // Crossed closings: nothing that was open survives.
        #expect(Outbound.stripTags("a<private>b<system-reminder>c</private>d</system-reminder>e") == "ae")
        #expect(Outbound.stripTags("1<system-reminder>2<persisted-output>3</persisted-output>4</system-reminder>5") == "15")
    }

    @Test func unclosedTags() {
        // Quoted in a sentence: kept ("comment marche <private>").
        #expect(Outbound.stripTags("explique comment marche <private> dans claude-mem") == "explique comment marche <private> dans claude-mem")
        // At the start of a line: a truncated or never-closed block is dropped up to the end.
        #expect(Outbound.stripTags("question\n<private>\nclé perso\nsuite") == "question\n")
        #expect(Outbound.stripTags("<system-reminder>tronqué au milieu…") == "")
        // A complete block inside an opening tag that is never closed is dropped all the same.
        #expect(Outbound.stripTags("parle de <private> et <system-reminder>x</system-reminder> fin") == "parle de <private> et  fin")
        // A closing tag without an opening one stays.
        #expect(Outbound.stripTags("a</private>b") == "a</private>b")
    }

    @Test func closingTagInsideAttributesIsNotAClose() {
        #expect(Outbound.stripTags(#"a<private note="</private>">b</private>c"#) == "ac")
    }

    @Test func multibyteTextAroundTags() {
        #expect(Outbound.stripTags("été <private>œuf 🎉</private> à Noël") == "été  à Noël")
    }

    @Test func cleanStripsThenRedacts() {
        let s = Outbound.clean("voir /Users/moi/x <private>secret</private> clé ghp_abcdefghijklmnopqrstuvwxyz0123456789 et a@b.fr",
                               home: "/Users/moi")
        #expect(s == "voir ~/x  clé <secret> et <e-mail>")
    }

    @Test func namedSecretPatterns() {
        let cases = [
            "AKIAABCDEFGHIJKLMNOP",
            "sk-ant-api03-abcdefghijklmnopqrstuvwxyz",
            "xoxb-1234567890-abcdefghij",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
            "sk_live_abcdefghijklmnopqrstuvwxyz",
            "AIzaSyA1234567890abcdefghijklmnopqrstuv",
            "glpat-abcdefghijklmnopqrstuvwxyz",
            "hf_abcdefghijklmnopqrstuvwxyz0123456",
            "npm_abcdefghijklmnopqrstuvwxyz0123456789",
            "dckr_pat_abcdefghijklmnopqrstuvwxyz012",
            "lin_api_" + String(repeating: "a", count: 40),
            "gsk_" + String(repeating: "A", count: 52),
            "pplx-" + String(repeating: "b", count: 48),
            "sbp_" + String(repeating: "0", count: 40),
            "PMAK-" + String(repeating: "a", count: 24) + "-" + String(repeating: "b", count: 34),
            "dp.pt." + String(repeating: "c", count: 43),
            "ya29.a0AfH6SMBabcdefghijklmnop",
        ]
        for c in cases {
            #expect(Diagnostic.redact("valeur \(c) fin", home: "/nulle-part") == "valeur <secret> fin", "\(c.prefix(10))")
        }
        #expect(Diagnostic.redact("https://moi:motdepasse@git.example.com/x", home: "/n") == "https://moi:<secret>@git.example.com/x")
        #expect(Diagnostic.redact("https://hooks.slack.com/services/T0123/B0456/abcdefghijklmnopqrstuvwx", home: "/n")
                == "https://hooks.slack.com/services/T0123/B0456/<secret>")
        #expect(Diagnostic.redact("Cookie: session=abcdef123456; id=9", home: "/n") == "Cookie: <secret>")
        #expect(Diagnostic.redact("-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----", home: "/n") == "<secret>")
        #expect(Diagnostic.redact("password: hunter2hunter2", home: "/n") == "password: <secret>")
        // Texte ordinaire intact.
        #expect(Diagnostic.redact("le ticket 123a45b6xzm avance, voir skill-creator", home: "/n") == "le ticket 123a45b6xzm avance, voir skill-creator")
    }

    @Test func jsonlLinesAreCleanedValueByValue() throws {
        let clean = #"{"type":"user","message":{"content":"bonjour"}}"#
        let tagged = #"{"type":"user","message":{"content":"a<private>b</private>c"}}"#
        let data = Data([clean, tagged, "pas du JSON <private>x</private>", ""].joined(separator: "\n").utf8)
        let out = String(decoding: Outbound.stripTagsJSONL(data), as: UTF8.self).components(separatedBy: "\n")
        #expect(out[0] == clean, "ligne sans balise : à l'octet près")
        let o = try JSONSerialization.jsonObject(with: Data(out[1].utf8)) as? [String: Any]
        #expect((o?["message"] as? [String: Any])?["content"] as? String == "ac")
        #expect(out[2] == "pas du JSON <private>x</private>", "ligne illisible gardée")
        #expect(out.count == 4)
        #expect(Outbound.stripTagsJSONL(Data(clean.utf8)) == Data(clean.utf8))
    }
}
