import AgtCore
import AgtLive
import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac from idle-sleeping while a Claude Code session works on a turn (registry status `busy`), so a long
/// run is not frozen halfway because nobody touched the keyboard. Only idle sleep: closing the lid or choosing Sleep
/// still sleeps, and the display can still turn off. Released 2 minutes after the last working session stops, so
/// the short gaps between two tool calls do not toggle it.
///
/// Off by default: Claude Code already runs `caffeinate -i` during each turn of an interactive session (measured on
/// 2.1.358). The setting stays for what it may not cover, such as an older version.
final class AwakeKeeper: @unchecked Sendable {
    static let enabledKey = "awake.while_working"
    static let grace: TimeInterval = 120

    private let lock = NSLock()
    private var assertion: IOPMAssertionID = 0
    private var held = false
    private var lastWorkingAt: Date?
    private(set) var working: [String] = []

    var isHeld: Bool { lock.withLock { held } }

    func update(_ sessions: [LiveSession], enabled: Bool, now: Date = Date()) {
        lock.withLock {
            working = sessions.filter { $0.entry.status == StallDetector.workingStatus }.map(\.entry.sessionId)
            if !working.isEmpty { lastWorkingAt = now }
            let want = enabled && lastWorkingAt.map { now.timeIntervalSince($0) < Self.grace } == true
            if want && !held {
                let reason = "Agent Companion: a Claude Code session is working" as CFString
                held = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                   IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &assertion) == kIOReturnSuccess
                if held { AgtLog.shared.info("veille : Mac gardé éveillé (\(working.count) session(s) au travail)") }
            } else if !want && held {
                IOPMAssertionRelease(assertion)
                held = false
                AgtLog.shared.info("veille : le Mac peut de nouveau se mettre en veille")
            }
        }
    }
}

extension Services {
    static let awake = AwakeKeeper()

    static func awakeEnabled(_ d: Daemon) -> Bool { d.setting(AwakeKeeper.enabledKey, as: Bool.self) ?? false }

    static func registerAwakeMethods(_ d: Daemon) {
        d.server.register("awake.status") { _ in
            ["enabled": .bool(awakeEnabled(d)), "held": .bool(awake.isHeld), "working": .int(Int64(awake.working.count))]
        }
    }
}
