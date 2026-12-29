import Foundation

/// What the app does while the daemon does not answer: how long it waits before each attempt, and what it tries.
public enum DaemonRecovery {
    public enum Step: Equatable, Sendable {
        /// Start the job launchd already knows.
        case start
        /// Write the LaunchAgent again and load it.
        case register
    }

    /// Seconds before attempt `n` (from 1): every 15 s during the first minute, then every minute.
    public static func delay(beforeAttempt n: Int) -> Double { n <= 4 ? 15 : 60 }

    /// `brew upgrade` unloads the daemon and deletes its LaunchAgent, then counts on the app being relaunched to
    /// register it again. An app that did not quit has nothing left to start (seen on 2026-12-24 with 0.5.71). The first
    /// attempt never registers: an installer may still be replacing the app at that point. A plist still in place means
    /// the job was only stopped or unloaded, which registering at launch already handles.
    public static func step(attempt n: Int, launchAgentExists: Bool) -> Step {
        n >= 2 && !launchAgentExists ? .register : .start
    }
}
