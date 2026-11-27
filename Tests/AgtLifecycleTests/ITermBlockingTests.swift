import AgtCore
@testable import AgtLive
import Foundation
import Testing

/// 24/11 : `AEDeterminePermissionToAutomateTarget` resté bloqué a figé le relevé, puis tout le démon ; et un réveil
/// attendait derrière la liste des onglets iTerm. Ni l'un ni l'autre ne doit plus attendre un terminal.
@Suite struct ITermBlockingTests {
    /// Vérification qui ne répond qu'au bout de `delay` secondes.
    static func slowITerm(delay: TimeInterval, answer: ITerm.Permission = .granted) -> ITerm {
        let t = ITerm()
        t.runningOverride = true
        t.probe = { _ in Thread.sleep(forTimeInterval: delay); return answer }
        return t
    }

    static func elapsed(_ f: () -> Void) -> TimeInterval {
        let start = Date(); f(); return Date().timeIntervalSince(start)
    }

    @Test func aStuckPermissionCheckIsBoundedThenCached() throws {
        let t = Self.slowITerm(delay: 4)
        var first: ITerm.Permission = .granted
        #expect(Self.elapsed { first = t.permission() } < 3)
        #expect(first == .unknown)
        // Pendant la vérification en cours, la réponse est immédiate (dernier état connu).
        var second: ITerm.Permission = .granted
        #expect(Self.elapsed { second = t.permission() } < 0.5)
        #expect(second == .unknown)
        // Le résultat arrivé en retard sert ensuite, sans revérifier.
        Thread.sleep(forTimeInterval: 4)
        var third: ITerm.Permission = .unknown
        #expect(Self.elapsed { third = t.permission() } < 0.5)
        #expect(third == .granted)
    }

    @Test func aStuckCheckLeavesTheTabListUnchanged() throws {
        let t = Self.slowITerm(delay: 4)
        #expect(t.sessionsIfAllowed() == nil)   // illisible pour l'instant, pas « aucun onglet »
        let closed = ITerm(); closed.runningOverride = false
        #expect(closed.sessionsIfAllowed() == [])
    }

    @Test func refreshNowDoesNotWaitForTheTerminal() throws {
        let sb = try LSandbox()
        let live = sb.lifecycle.live
        live.iterm = Self.slowITerm(delay: 5)
        #expect(Self.elapsed { _ = live.refreshNow() } < 1.5)
        // Une seconde demande pendant que la liste des onglets attend encore le terminal.
        #expect(Self.elapsed { _ = live.refreshNow() } < 1.5)
    }
}
