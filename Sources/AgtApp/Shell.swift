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

/// Raccourci global ⌃⌥Espace (Carbon : seul moyen sans autorisation d'accessibilité).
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

/// Notifications du démon (fin d'hibernation, session réveillée…) avec l'action « Réveiller ».
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    weak var model: AppModel?
    private var configured = false
    private var authorized = true

    /// Le centre de notifications exige un paquet `.app` : l'exécutable de `.build/debug` (captures) porte un
    /// identifiant de paquet par son Info.plist intégré, mais `UNUserNotificationCenter` y lève une exception.
    var hasAppBundle: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    func configure() {
        guard !configured, hasAppBundle else { return }
        configured = true
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let wake = UNNotificationAction(identifier: "wake", title: "Réveiller", options: [.foreground])
        let go = UNNotificationAction(identifier: "bus.go", title: "Aller à la session", options: [.foreground])
        let read = UNNotificationAction(identifier: "bus.read", title: "Marquer lu", options: [])
        let tab = UNNotificationAction(identifier: "focus", title: L("Aller à l'onglet"), options: [])
        c.setNotificationCategories([UNNotificationCategory(identifier: "session", actions: [wake], intentIdentifiers: []),
                                     UNNotificationCategory(identifier: "bus", actions: [go, read], intentIdentifiers: []),
                                     UNNotificationCategory(identifier: "hook", actions: [tab], intentIdentifiers: [])])
        c.requestAuthorization(options: [.alert, .sound]) { ok, err in
            if !ok { AgtLog.shared.info("notifications refusées\(err.map { " : \($0)" } ?? "")") }
            Task { @MainActor in Notifier.shared.authorized = ok }
        }
        // L'autorisation se change dans Réglages Système : on la relit au retour dans l'app.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in _ = await Notifier.shared.status() }
        }
    }

    /// État actuel de l'autorisation, relu auprès de macOS (et retenu pour `post`).
    func status() async -> UNAuthorizationStatus {
        guard hasAppBundle else { return .denied }
        let s = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        authorized = s == .authorized || s == .provisional
        return s
    }

    /// Demande l'autorisation. macOS ne pose la question qu'une fois : si elle a été refusée,
    /// seule la page Notifications de Réglages Système peut la rendre, on l'ouvre donc à la place.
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
        // Une capture d'écran (`AGT_SNAPSHOT_DIR`) n'affiche rien à l'utilisateur.
        if ProcessInfo.processInfo.environment["AGT_SNAPSHOT_DIR"] != nil { return }
        guard authorized, hasAppBundle else { return fallback(data) }
        let content = UNMutableNotificationContent()
        content.title = data?["title"]?.stringValue ?? "Agent Companion"
        content.body = data?["body"]?.stringValue ?? ""
        if data?["action"]?.stringValue == "bus", let bus = data?["bus"]?.stringValue, let thread = data?["thread"]?.stringValue {
            content.userInfo = ["bus": bus, "thread": thread]
            content.categoryIdentifier = "bus"
        } else if let sid = data?["session"]?.stringValue {
            content.userInfo = ["session": sid]
            if data?["action"]?.stringValue == "wake" { content.categoryIdentifier = "session" }
            // Hooks de Claude Code (permission, tour fini, rappel) : un clic amène l'onglet de la session.
            if data?["action"]?.stringValue == "focus" {
                content.userInfo = ["session": sid, "focus": true]
                content.categoryIdentifier = "hook"
                // Une notification par session et par catégorie : la suivante remplace la précédente.
                let id = "hook.\(sid).\(data?["category"]?.stringValue ?? "")"
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                return
            }
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Notifications refusées à l'app : notification simple par osascript, sans le bouton « Réveiller ».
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
        let bus = info["bus"] as? String, thread = info["thread"] as? String
        let action = (info["focus"] as? Bool) == true && response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? "focus" : response.actionIdentifier
        Task { @MainActor in
            defer { completionHandler() }
            if let bus, let thread { self.respondBus(action: action, bus: bus, thread: thread) }
            else if let sid { self.respond(action: action, session: sid) }
        }
    }

    /// Notification du bus (P10) : « Aller à la session », « Marquer lu », ou clic → le fil.
    func respondBus(action: String, bus: String, thread: String) {
        guard let model else { return }
        AgtLog.shared.info("réponse à la notification du bus : \(action) #\(thread)")
        switch action {
        case "bus.go": model.busGo(bus: bus, thread: thread)
        case "bus.read": Task { await model.act("bus.read", ["bus": .string(bus), "thread": .string(thread)]) }
        default: model.showBusThread(bus: bus, thread: thread)
        }
    }

    /// Réponse à une notification : « Réveiller », ou clic → fiche de la session (P4).
    func respond(action: String, session sid: String) {
        guard let model else { return }
        AgtLog.shared.info("réponse à la notification : \(action == "wake" ? "Réveiller" : action == "focus" ? "aller à l'onglet" : "ouvrir la fiche") \(sid)")
        if action == "wake", let s = model.session(sid) {
            model.wake([s])
        } else if action == "focus", let s = model.session(sid), s.state.isLive {
            // Même chemin que « Aller à l'onglet » de la fiche.
            model.open(s)
        } else {
            model.pane = .sessions
            model.scope = .all
            model.filterText = ""
            model.selection = [sid]
            model.detailTab = .fiche
            AppActivation.bringToFront()
        }
    }

    /// Recette de P4 sans autorisation de notifications : `AGT_SIMULATE_NOTIFICATION=wake:<id>` ou `open:<id>`
    /// rejoue la réponse, par le même chemin qu'un clic, une fois les sessions chargées.
    func simulateFromEnvironment() {
        guard let v = ProcessInfo.processInfo.environment["AGT_SIMULATE_NOTIFICATION"] else { return }
        let parts = v.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            self.respond(action: parts[0] == "wake" ? "wake" : UNNotificationDefaultActionIdentifier, session: parts[1])
        }
    }
}
