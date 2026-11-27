import AgtCore
import Foundation
import ServiceManagement

/// Enregistrement du démon au login (spec §12) : `SMAppService.agent`, avec repli sur un LaunchAgent
/// chargé par `launchctl bootstrap` si macOS refuse.
enum DaemonManager {
    enum Mode: String { case smAppService = "SMAppService", launchctl = "launchctl", none = "aucun" }

    static var bundledDaemon: URL? {
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agcod")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }

    static var fallbackPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(AgtIdentity.daemonPlistName)")
    }

    static var service: SMAppService { SMAppService.agent(plistName: AgtIdentity.daemonPlistName) }

    /// Copie de l'app mise à la corbeille pendant qu'elle tournait (réinstallation). Elle ne doit jamais enregistrer
    /// le démon : launchd le rattacherait à ce paquet, et dès que la corbeille est vidée ou que LaunchServices oublie
    /// la copie, le démon ne démarre plus (« Missing container for matching BTMItem », vécu le 2026-11-22).
    static var bundleIsStale: Bool { Bundle.main.bundlePath.contains("/.Trash/") }
    static let staleMessage = "cette copie de l'app a été remplacée : quitter puis rouvrir Agent Companion"

    /// En mode repli, désactive l'enregistrement SMAppService resté actif : sinon launchd chargerait à la connexion
    /// un second service au même label. Rien à faire quand le job chargé sous ce label vient du plist de repli :
    /// SMAppService le dit alors « actif », et s'en désinscrire déchargerait le démon de repli lui-même (vécu le
    /// 2026-11-24 au premier lancement sous `app.agentcompanion` : démon arrêté une seconde après son démarrage).
    /// La désinscription décharge le label en différé : le repli n'est rechargé qu'une fois le label libre.
    static func retireServiceForFallback() {
        if let loaded = loadedJobPath(), samePath(loaded, fallbackPlist.path) { return }
        let s = service
        guard s.status == .enabled || s.status == .requiresApproval else { return }
        let sem = DispatchSemaphore(value: 0)
        s.unregister { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 10)
        waitUntilUnloaded()
        launchctl(["bootstrap", "gui/\(getuid())", fallbackPlist.path])
    }

    /// Plist du job chargé sous le label du démon (ligne `path =` de `launchctl print`), nil s'il n'est pas chargé.
    static func loadedJobPath() -> String? {
        let (status, out) = launchctlOutput(["print", "gui/\(getuid())/\(AgtIdentity.daemonLabel)"])
        guard status == 0 else { return nil }
        return out.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("path = ") }
            .map { String($0.dropFirst("path = ".count)) }
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).resolvingSymlinksInPath().path == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }

    /// Attend que le label du démon ne soit plus chargé, 10 s au plus : launchd le garde jusqu'à la sortie du
    /// processus, et un `bootstrap` envoyé avant échoue sans rien relancer.
    static func waitUntilUnloaded(timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while launchctl(["print", "gui/\(getuid())/\(AgtIdentity.daemonLabel)"]) == 0 && Date() < deadline {
            usleep(200_000)
        }
    }

    /// macOS attend l'accord de l'utilisateur (Réglages Système › Général › Ouverture) pour lancer le démon.
    /// Sans objet en mode repli launchctl, qui ne passe pas par cet accord.
    static var needsApproval: Bool {
        !FileManager.default.fileExists(atPath: fallbackPlist.path) && service.status == .requiresApproval
    }

    static func statusLabel(_ s: SMAppService.Status) -> String {
        switch s {
        case .notRegistered: return L("non enregistré")
        case .enabled: return L("actif")
        case .requiresApproval: return L("à autoriser")
        case .notFound: return L("introuvable")
        @unknown default: return L("inconnu")
        }
    }

    /// Enregistre le démon s'il ne l'est pas. Rend le mode retenu et un éventuel message.
    @discardableResult
    static func ensureRegistered() -> (Mode, String?) {
        guard bundledDaemon != nil else { return (.none, "démon absent du paquet (lancement hors .app)") }
        guard !bundleIsStale else { return (.none, staleMessage) }
        if FileManager.default.fileExists(atPath: fallbackPlist.path) {
            retireServiceForFallback()
            return (.launchctl, nil)
        }
        let s = service
        switch s.status {
        case .enabled:
            return (.smAppService, nil)
        case .requiresApproval:
            return (.smAppService, "à autoriser dans Réglages Système › Général › Ouverture")
        default:
            do {
                try s.register()
                switch s.status {
                case .enabled: return (.smAppService, nil)
                case .requiresApproval: return (.smAppService, "à autoriser dans Réglages Système › Général › Ouverture")
                default: return installFallback(reason: "SMAppService : statut \(statusLabel(s.status)) après register")
                }
            } catch {
                return installFallback(reason: "SMAppService a refusé : \(error.localizedDescription)")
            }
        }
    }

    static func installFallback(reason: String) -> (Mode, String?) {
        guard let agcod = bundledDaemon else { return (.none, reason) }
        let plist: [String: Any] = [
            "Label": AgtIdentity.daemonLabel,
            "ProgramArguments": [agcod.path],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Background",
        ]
        do {
            try FileManager.default.createDirectory(at: fallbackPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: fallbackPlist)
            launchctl(["bootstrap", "gui/\(getuid())", fallbackPlist.path])
            return (.launchctl, "repli launchctl (\(reason))")
        } catch {
            return (.none, "repli impossible : \(error.localizedDescription)")
        }
    }

    /// Désenregistre puis réenregistre le démon (SMAppService), ou recharge le LaunchAgent de repli.
    static func reregister() -> String {
        guard !bundleIsStale else { return "échec \(staleMessage)" }
        if FileManager.default.fileExists(atPath: fallbackPlist.path) {
            retireServiceForFallback()
            launchctl(["bootout", "gui/\(getuid())/\(AgtIdentity.daemonLabel)"])
            waitUntilUnloaded()
            launchctl(["bootstrap", "gui/\(getuid())", fallbackPlist.path])
            return "ok launchctl"
        }
        let s = service
        if s.status == .enabled || s.status == .requiresApproval {
            let sem = DispatchSemaphore(value: 0)
            s.unregister { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 10)
        }
        let (mode, msg) = ensureRegistered()
        return summary(mode, msg)
    }

    /// Réponse de `--reregister-daemon` : sans le préfixe `ok`, `Launcher` sort en erreur.
    static func summary(_ mode: Mode, _ msg: String?) -> String {
        mode == .none ? "échec \(msg ?? "")" : "ok \(mode.rawValue)" + (msg.map { " — \($0)" } ?? "")
    }

    /// Relance le démon (bouton « Relancer le démon »).
    static func restart() {
        if launchctl(["kickstart", "-k", "gui/\(getuid())/\(AgtIdentity.daemonLabel)"]) != 0 {
            _ = ensureRegistered()
        }
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }

    /// `launchctl` dont on lit la sortie standard (`print`).
    static func launchctlOutput(_ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
