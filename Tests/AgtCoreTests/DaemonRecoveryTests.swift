@testable import AgtCore
import Testing

struct DaemonRecoveryTests {
    @Test func aMissingLaunchAgentIsRegisteredFromTheSecondAttempt() {
        #expect(DaemonRecovery.step(attempt: 1, launchAgentExists: false) == .start)
        #expect(DaemonRecovery.step(attempt: 2, launchAgentExists: false) == .register)
        #expect(DaemonRecovery.step(attempt: 9, launchAgentExists: false) == .register)
    }

    @Test func aPresentLaunchAgentIsOnlyStarted() {
        for n in 1...5 { #expect(DaemonRecovery.step(attempt: n, launchAgentExists: true) == .start) }
    }

    @Test func attemptsSlowDownAfterAMinute() {
        #expect((1...6).map(DaemonRecovery.delay(beforeAttempt:)) == [15, 15, 15, 15, 60, 60])
    }
}
