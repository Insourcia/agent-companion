import AgtCore
import AppKit

/// Keeps `AgtPaths.presenceFile` in step with whether someone is at the Mac: present while the user session is
/// active and the screen awake and unlocked, absent otherwise. Claude Code (2.1.181+) holds back its Remote Control
/// phone notifications while the file named by `CLAUDE_CLIENT_PRESENCE_FILE` exists, so they reach the phone only
/// once you have walked away. The `claude` shell function sets the variable (`ShellHook`, version 3).
@MainActor
final class PresenceFile: ObservableObject {
    static let shared = PresenceFile()
    static let enabledKey = "presence.enabled"

    enum Away: Equatable { case locked, screenAsleep, systemAsleep, otherUser }

    /// Why nobody is at the Mac, or nil when someone is.
    @Published private(set) var away: Away?
    @Published var enabled = UserDefaults.standard.object(forKey: PresenceFile.enabledKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey); write() }
    }

    private let url = AgtPaths().presenceFile
    private var locked = false, screenAsleep = false, systemAsleep = false, otherUser = false
    private var tokens: [NSObjectProtocol] = []

    func start() {
        guard tokens.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let dist = DistributedNotificationCenter.default()
        func on(_ c: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor (PresenceFile) -> Void) {
            tokens.append(c.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { guard let self else { return }; change(self); self.update() }
            })
        }
        on(dist, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        on(dist, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false }
        on(ws, NSWorkspace.screensDidSleepNotification) { $0.screenAsleep = true }
        on(ws, NSWorkspace.screensDidWakeNotification) { $0.screenAsleep = false }
        on(ws, NSWorkspace.willSleepNotification) { $0.systemAsleep = true }
        on(ws, NSWorkspace.didWakeNotification) { $0.systemAsleep = false }
        on(ws, NSWorkspace.sessionDidResignActiveNotification) { $0.otherUser = true }
        on(ws, NSWorkspace.sessionDidBecomeActiveNotification) { $0.otherUser = false }
        update()
    }

    /// The app is quitting: nobody tracks presence any more, so phone notifications go through again.
    func stop() { try? FileManager.default.removeItem(at: url) }

    private func update() {
        away = systemAsleep ? .systemAsleep : otherUser ? .otherUser : locked ? .locked : screenAsleep ? .screenAsleep : nil
        write()
    }

    private func write() {
        let fm = FileManager.default
        if enabled && away == nil {
            guard !fm.fileExists(atPath: url.path) else { return }
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data())
        } else {
            try? fm.removeItem(at: url)
        }
    }
}
