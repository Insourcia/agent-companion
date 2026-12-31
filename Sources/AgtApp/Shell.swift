import AgtCore
import AgtQuota
import AppKit
import Carbon.HIToolbox
import SwiftUI
import UserNotifications

@MainActor
enum AppActivation {
    static func bringToFront(_ openWindow: OpenWindowAction? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true && $0.canBecomeMain }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            openWindow?(id: "main")
        }
    }
}

/// Global shortcut ⌃⌥Space (Carbon: the only way without the accessibility permission).
@MainActor
final class HotKey {
    static let shared = HotKey()
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var action: (() -> Void)?

    func setEnabled(_ on: Bool) {
        if on { register() } else { unregister() }
    }

    private func register() {
        guard ref == nil else { return }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { HotKey.shared.action?() } }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x4147_5443), id: 1) // 'AGTC'
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &ref)
        if status != noErr { AgtLog.shared.error("raccourci global ⌃⌥Espace refusé (\(status)) : déjà pris par une autre app ?") }
    }

    private func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }
}

/// Daemon notifications (hibernation finished, session woken…) with the "Réveiller" action.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    weak var model: AppModel?
    private var configured = false
    private var authorized = true

    /// The notification center requires a `.app` bundle: the `.build/debug` executable (screenshots) carries a
    /// bundle identifier through its embedded Info.plist, but `UNUserNotificationCenter` throws an exception there.
    var hasAppBundle: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    func configure() {
        guard !configured, hasAppBundle else { return }
        configured = true
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let wake = UNNotificationAction(identifier: "wake", title: L("Wake"), options: [.foreground])
        let go = UNNotificationAction(identifier: "bus.go", title: L("Go to session"), options: [.foreground])
        let tab = UNNotificationAction(identifier: "focus", title: L("Go to tab"), options: [])
        let allow = UNNotificationAction(identifier: "perm.allow", title: L("Allow"), options: [])
        let deny = UNNotificationAction(identifier: "perm.deny", title: L("Deny"), options: [.destructive])
        let move = UNNotificationAction(identifier: "move", title: L("Move session"), options: [])
        let stayClosed = UNNotificationAction(identifier: "wakeup.cancel", title: L("Cancel wake-up"), options: [])
        c.setNotificationCategories([UNNotificationCategory(identifier: "session", actions: [wake], intentIdentifiers: []),
                                     UNNotificationCategory(identifier: "bus", actions: [go], intentIdentifiers: []),
                                     UNNotificationCategory(identifier: "hook", actions: [tab], intentIdentifiers: []),
                                     UNNotificationCategory(identifier: "permission", actions: [allow, deny, tab], intentIdentifiers: []),
                                     UNNotificationCategory(identifier: "move", actions: [move], intentIdentifiers: []),
                                     UNNotificationCategory(identifier: "scheduled", actions: [stayClosed], intentIdentifiers: [])])
        c.requestAuthorization(options: [.alert, .sound]) { ok, err in
            if !ok { AgtLog.shared.info("notifications refusées\(err.map { " : \($0)" } ?? "")") }
            Task { @MainActor in Notifier.shared.authorized = ok }
        }
        // The permission is changed in System Settings: reread it when coming back to the app.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in _ = await Notifier.shared.status() }
        }
    }

    /// Current permission state, reread from macOS (and kept for `post`).
    func status() async -> UNAuthorizationStatus {
        guard hasAppBundle else { return .denied }
        let s = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        authorized = s == .authorized || s == .provisional
        return s
    }

    /// Requests the permission. macOS only asks once: if it was denied,
    /// only the Notifications page of System Settings can grant it, so we open that instead.
    func requestOrOpenSettings() async -> UNAuthorizationStatus {
        configure()
        switch await status() {
        case .notDetermined:
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        case .denied:
            Self.openSystemSettings()
        default: break
        }
        return await status()
    }

    static func openSystemSettings() {
        let base = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        let id = Bundle.main.bundleIdentifier ?? ""
        for s in ["\(base)?id=\(id)", base] {
            if let u = URL(string: s), NSWorkspace.shared.open(u) { return }
        }
    }

    func post(_ data: JSONValue?) {
        configure()
        AgtLog.shared.info("notification du démon (session \(data?["session"]?.stringValue ?? "—"), action \(data?["action"]?.stringValue ?? "—"), autorisée \(authorized))")
        // A screenshot run (`AGT_SNAPSHOT_DIR`) shows nothing to the user.
        if ProcessInfo.processInfo.environment["AGT_SNAPSHOT_DIR"] != nil { return }
        guard authorized, hasAppBundle else { return fallback(data) }
        let content = UNMutableNotificationContent()
        content.title = data?["title"]?.stringValue ?? "Agent Companion"
        content.body = data?["body"]?.stringValue ?? ""
        if let url = data?["url"]?.stringValue {
            content.userInfo = ["url": url]
        } else if data?["action"]?.stringValue == "effort", let p = data?["profile"]?.intValue {
            content.userInfo = ["effort": p]
        } else if data?["action"]?.stringValue == "bus", let bus = data?["bus"]?.stringValue, let thread = data?["thread"]?.stringValue {
            content.userInfo = ["bus": bus, "thread": thread]
            content.categoryIdentifier = "bus"
        } else if let sid = data?["session"]?.stringValue {
            content.userInfo = ["session": sid]
            if data?["action"]?.stringValue == "wake" { content.categoryIdentifier = "session" }
            // Session closed with a scheduled wake-up to come: its button leaves it closed.
            if data?["action"]?.stringValue == "scheduled" { content.categoryIdentifier = "scheduled" }
            // A permission request held by `agco hook permission`: Allow and Deny answer it, a click brings up the tab.
            if data?["action"]?.stringValue == "permission", let ask = data?["ask"]?.stringValue {
                content.userInfo = ["session": sid, "focus": true, "ask": ask]
                content.categoryIdentifier = "permission"
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "perm.\(ask)", content: content, trigger: nil))
                return
            }
            // Session that stopped before a usage limit: its button moves it to the account with headroom.
            if data?["action"]?.stringValue == "move", let to = data?["to"]?.stringValue {
                content.userInfo = ["session": sid, "to": to]
                content.categoryIdentifier = "move"
            }
            // Claude Code hooks (permission, finished turn, reminder): a click brings up the session's tab.
            if data?["action"]?.stringValue == "focus" {
                content.userInfo = ["session": sid, "focus": true]
                content.categoryIdentifier = "hook"
                // One notification per session and per category: the next one replaces the previous one.
                let id = "hook.\(sid).\(data?["category"]?.stringValue ?? "")"
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                return
            }
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Notifications denied to the app: plain notification via osascript, without the "Réveiller" button.
    private func fallback(_ data: JSONValue?) {
        let title = data?["title"]?.stringValue ?? "Agent Companion"
        let body = data?["body"]?.stringValue ?? ""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run", "--", title, body]
        try? p.run()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let sid = info["session"] as? String
        let bus = info["bus"] as? String, thread = info["thread"] as? String, to = info["to"] as? String
        let ask = info["ask"] as? String
        let effort = info["effort"] as? Int64
        let url = (info["url"] as? String).flatMap(URL.init(string:))
        let action = (info["focus"] as? Bool) == true && response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? "focus" : response.actionIdentifier
        Task { @MainActor in
            defer { completionHandler() }
            if let url {
                if action == UNNotificationDefaultActionIdentifier, url.scheme == "https" { NSWorkspace.shared.open(url) }
            } else if let effort {
                // "Put the effort back?": the window lists the lowered sessions.
                guard action == UNNotificationDefaultActionIdentifier, let card = self.model?.quotaCards.first(where: { $0.profileID == effort }) else { return }
                self.model?.switchRequest = .init(card: card, mode: .effort)
                AppActivation.bringToFront()
            } else if let ask, action == "perm.allow" || action == "perm.deny" {
                AgtLog.shared.info("réponse à la notification : permission \(action) \(ask.prefix(8))")
                self.model?.decidePermission(id: ask, allow: action == "perm.allow")
            } else if let bus, let thread { self.respondBus(action: action, bus: bus, thread: thread) }
            else if let sid, action == "move", let to { self.move(session: sid, to: to) }
            else if let sid { self.respond(action: action, session: sid) }
        }
    }

    /// Bus notification (P10): "Aller à la session", or click → the thread.
    func respondBus(action: String, bus: String, thread: String) {
        guard let model else { return }
        AgtLog.shared.info("réponse à la notification du bus : \(action) #\(thread)")
        switch action {
        case "bus.go": model.busGo(bus: bus, thread: thread)
        default: model.showBusThread(bus: bus, thread: thread)
        }
    }

    /// Response to a notification: "Réveiller", or click → the session's detail pane (P4).
    func respond(action: String, session sid: String) {
        guard let model else { return }
        AgtLog.shared.info("réponse à la notification : \(action == "wake" ? "Réveiller" : action == "wakeup.cancel" ? "annuler le réveil" : action == "focus" ? "aller à l'onglet" : "ouvrir la fiche") \(sid)")
        if action == "wakeup.cancel" {
            model.cancelScheduledWake(sid)
        } else if action == "wake", let s = model.session(sid) {
            model.wake([s])
        } else if action == "focus", let s = model.session(sid), s.state.isLive {
            // Same path as the detail pane's "Aller à l'onglet".
            model.open(s)
        } else {
            model.pane = .sessions
            model.scope = .all
            model.filterText = ""
            model.selection = [sid]
            model.detailTab = .card
            AppActivation.bringToFront()
        }
    }

    /// "Move session" on the notification of a session that stopped before a usage limit: the same move as the
    /// card's button. The app may be hidden, so a refusal comes back as a notification.
    func move(session sid: String, to configDir: String) {
        guard let model else { return }
        AgtLog.shared.info("notification response: move \(sid.prefix(8))")
        Task {
            _ = await model.act("sessions.relocate", ["id": .string(sid), "to": .string(configDir)]) { reason in
                let title = model.session(sid)?.title ?? String(sid.prefix(8))
                self.post(["title": .string(L(format: "%@ was not moved", title)), "body": .string(reason), "session": .string(sid)])
            }
        }
    }

    /// P4 acceptance test without notification permission: `AGT_SIMULATE_NOTIFICATION=wake:<id>` or `open:<id>`
    /// replays the response, through the same path as a click, once the sessions are loaded.
    func simulateFromEnvironment() {
        guard let v = ProcessInfo.processInfo.environment["AGT_SIMULATE_NOTIFICATION"] else { return }
        let parts = v.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            self.respond(action: parts[0] == "wake" ? "wake" : UNNotificationDefaultActionIdentifier, session: parts[1])
        }
    }
}
