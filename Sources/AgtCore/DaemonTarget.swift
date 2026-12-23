import Foundation

/// Which copy of the app the daemon's LaunchAgent runs (`~/Library/LaunchAgents/app.agentcompanion.daemon.plist`).
/// The plist names the daemon by its path, so it outlives the copy that wrote it: on 2026-12-05 a downloaded 0.5.15 in
/// /Applications kept reloading a plist that pointed to a 0.5.13 built in ~/Applications. Once the old copy went to the
/// Trash, the daemon no longer started, with no message.
public enum DaemonTarget {
    /// True when the plist must be rewritten for this copy's daemon (`mine`, symlinks resolved like `registered`):
    /// - the plist names no daemon, or one that no longer exists;
    /// - this copy is installed in an Applications folder and the plist names another copy. A build launched from a
    ///   working tree (`build/Agent Companion.app`) does not take the daemon from the installed app.
    public static func needsRewrite(registered: String?, mine: String, registeredExists: Bool, home: String) -> Bool {
        guard let registered, registeredExists else { return true }
        guard registered != mine else { return false }
        return isInstalled(mine, home: home)
    }

    /// The daemon the plist must name when this copy (`mine`) writes it: its own, unless it is a build output and an
    /// installed copy exists. `brew upgrade` deletes the plist, then reopens the app by its identifier: on 2026-12-22
    /// macOS picked an old `build/Agent Companion.app`, which found no plist and registered its own 0.5.67 daemon over
    /// the 0.5.68 just installed.
    public static func daemon(mine: String, installedDaemons: [String], home: String) -> String {
        isInstalled(mine, home: home) ? mine : installedDaemons.first ?? mine
    }

    /// Where an installed copy keeps its daemon, in order of preference.
    public static func installedCandidates(home: String) -> [String] {
        ["/Applications", (home as NSString).appendingPathComponent("Applications")]
            .map { $0 + "/Agent Companion.app/Contents/Helpers/agcod" }
    }

    /// A copy installed by the user: in /Applications or ~/Applications, not a build output.
    public static func isInstalled(_ path: String, home: String) -> Bool {
        let roots = ["/Applications/", (home as NSString).appendingPathComponent("Applications") + "/"]
        return roots.contains { path.hasPrefix($0) }
    }
}
