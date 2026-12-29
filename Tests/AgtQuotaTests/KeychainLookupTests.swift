@testable import AgtQuota
import Foundation
import Testing

/// Token lookup: "missing" and "failure" are no longer confused. Made-up values.
@Suite struct KeychainLookupTests {
    let dir = "/home/alice/.claude-work"
    let item = #"{"claudeAiOauth":{"accessToken":"jeton-essai","expiresAt":1900000000000}}"#

    @Test func anItemThatExistsIsFound() {
        let r = ClaudeKeychain.lookup(configDir: dir) { _ in (0, item) }
        #expect(r.token?.access == "jeton-essai")
        #expect(r.token?.expiresAt == 1_900_000_000_000)
    }

    @Test func code44IsAbsent() {
        let r = ClaudeKeychain.lookup(configDir: dir) { _ in (ClaudeKeychain.notFound, "") }
        guard case .absent = r else { Issue.record("attendu .absent, reçu \(r)"); return }
    }

    @Test func aTimeoutIsRetriedOnce() {
        var calls = 0
        let r = ClaudeKeychain.lookup(configDir: dir) { _ in
            calls += 1
            return calls == 1 ? (ClaudeKeychain.timedOut, "") : (0, item)
        }
        #expect(r.token?.access == "jeton-essai")
        #expect(calls == 2)
    }

    @Test func twoTimeoutsAreAFailureNotAnAbsence() {
        let r = ClaudeKeychain.lookup(configDir: dir) { _ in (ClaudeKeychain.timedOut, "") }
        guard case .failed(let why) = r else { Issue.record("attendu .failed, reçu \(r)"); return }
        #expect(why.contains("6 s"))
    }

    @Test func aRefusalIsAFailureWithItsCode() {
        let r = ClaudeKeychain.lookup(configDir: dir) { _ in (36, "") }
        guard case .failed(let why) = r else { Issue.record("attendu .failed, reçu \(r)"); return }
        #expect(why.contains("36"))
    }

    @Test func aFailureOnTheFirstFormDoesNotHideTheSecond() {
        // The named account fails, the item without an account has the token.
        let r = ClaudeKeychain.lookup(configDir: dir) { args in args.contains("-a") ? (36, "") : (0, item) }
        #expect(r.token != nil)
    }

    @Test func anItemWithoutOauthIsAbsent() {
        let r = ClaudeKeychain.lookup(configDir: dir) { _ in (0, #"{"autre":1}"#) }
        guard case .absent = r else { Issue.record("attendu .absent, reçu \(r)"); return }
    }
}
