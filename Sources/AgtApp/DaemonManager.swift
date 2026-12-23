import AgtCore
import Foundation
import Security
import ServiceManagement

/// Registers the daemon at login (spec §12): `SMAppService.agent`, falling back to a LaunchAgent
/// loaded by `launchctl bootstrap` if macOS refuses.
enum DaemonManager {
    enum Mode: String {
        case smAppService = "SMAppService", launchctl = "launchctl", none = "aucun"
        var label: String { self == .none ? L("none") : rawValue }
    }

    static var bundledDaemon: URL? {
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agcod")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }

    /// The daemon the LaunchAgent must run: this copy's, or the installed app's when this copy is a build output.
    static var targetDaemon: URL? {
        guard let mine = bundledDaemon else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let installed = DaemonTarget.installedCandidates(home: home).filter { FileManager.default.isExecutableFile(atPath: $0) }
        return URL(fileURLWithPath: DaemonTarget.daemon(mine: mine.path, installedDaemons: installed, home: home))
    }

    static var fallbackPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(AgtIdentity.daemonPlistName)")
    }

    static var service: SMAppService { SMAppService.agent(plistName: AgtIdentity.daemonPlistName) }

    /// The copy of the app that registered the daemon: its path and build number.
    static let registeredForKey = "daemonRegisteredFor"
    static var currentBundleKey: String {
        "\(Bundle.main.bundlePath)#\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")"
    }

    /// Copy of the app moved to the Trash while it was running (reinstall). It must never register
    /// the daemon: launchd would attach it to this bundle, and as soon as the Trash is emptied or LaunchServices forgets
    /// the copy, the daemon no longer starts ("Missing container for matching BTMItem", seen on 2026-11-22).
    static var bundleIsStale: Bool { Bundle.main.bundlePath.contains("/.Trash/") }
    static var staleMessage: String { L("this copy of the app was replaced: quit, then reopen Agent Companion") }

    /// In fallback mode, disables the SMAppService registration left active: otherwise launchd would load at login
    /// a second service under the same label. Nothing to do when the job loaded under that label comes from the fallback
    /// plist: SMAppService then reports it "enabled", and unregistering would unload the fallback daemon itself (seen on
    /// 2026-11-24 on the first launch under `app.agentcompanion`: daemon stopped a second after starting).
    /// Unregistering unloads the label lazily: the fallback is reloaded only once the label is free.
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

    /// Plist of the job loaded under the daemon label (`path =` line of `launchctl print`), nil if it is not loaded.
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

    /// Waits until the daemon label is no longer loaded, 10 s at most: launchd keeps it until the process
    /// exits, and a `bootstrap` sent before that fails without restarting anything.
    static func waitUntilUnloaded(timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while launchctl(["print", "gui/\(getuid())/\(AgtIdentity.daemonLabel)"]) == 0 && Date() < deadline {
            usleep(200_000)
        }
    }

    /// macOS waits for the user's approval (System Settings › General › Login Items) to launch the daemon.
    /// Not applicable in launchctl fallback mode, which does not go through that approval.
    static var needsApproval: Bool {
        !FileManager.default.fileExists(atPath: fallbackPlist.path) && service.status == .requiresApproval
    }

    static func statusLabel(_ s: SMAppService.Status) -> String {
        switch s {
        case .notRegistered: return L("not registered")
        case .enabled: return L("running")
        case .requiresApproval: return L("needs approval")
        case .notFound: return L("not found")
        @unknown default: return L("unknown")
        }
    }

    /// Registers the daemon if it is not registered. Returns the mode used and an optional message.
    @discardableResult
    static func ensureRegistered() -> (Mode, String?) {
        guard bundledDaemon != nil else { return (.none, L("daemon missing from the bundle (launched outside the .app)")) }
        guard !bundleIsStale else { return (.none, staleMessage) }
        if FileManager.default.fileExists(atPath: fallbackPlist.path) {
            retireServiceForFallback()
            if fallbackNeedsRewrite() { return switchToLaunchAgent() }
            if loadedJobPath() == nil { launchctl(["bootstrap", "gui/\(getuid())", fallbackPlist.path]) }
            startIfStopped()
            return (.launchctl, nil)
        }
        // Builds without a Developer ID: macOS may refuse to spawn the SMAppService daemon after each replacement or
        // update (EX_CONFIG) while still reporting it enabled, until a new approval in Login Items (seen on 2026-11-28
        // with 0.5.2 to 0.5.3, then 0.5.3 to 0.5.4). The LaunchAgent keeps the same plist and program path across
        // versions and survives them, as on every Mac that already runs it.
        if !signedWithDeveloperID { return switchToLaunchAgent() }
        let s = service
        let registeredBefore = UserDefaults.standard.string(forKey: registeredForKey)
        if s.status == .enabled, registeredBefore != currentBundleKey {
            // Registered by another copy of the app (replaced by hand, or before an update): launchd keeps the old
            // bundle's identity and refuses to spawn the new daemon (EX_CONFIG, seen on 2026-11-28 after replacing
            // 0.4.0 with 0.5.0). Registering again attaches the daemon to this copy.
            let sem = DispatchSemaphore(value: 0)
            s.unregister { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 10)
            waitUntilUnloaded()
        }
        switch s.status {
        case .enabled:
            UserDefaults.standard.set(currentBundleKey, forKey: registeredForKey)
            return (.smAppService, nil)
        case .requiresApproval:
            return (.smAppService, L("to allow in System Settings › General › Login Items"))
        default:
            do {
                try s.register()
                switch s.status {
                case .enabled:
                    UserDefaults.standard.set(currentBundleKey, forKey: registeredForKey)
                    return (.smAppService, nil)
                case .requiresApproval: return (.smAppService, L("to allow in System Settings › General › Login Items"))
                default: return installFallback(reason: L(format: "SMAppService: status %@ after register", statusLabel(s.status)))
                }
            } catch {
                return installFallback(reason: L(format: "SMAppService refused: %@", error.localizedDescription))
            }
        }
    }

    /// The LaunchAgent runs a daemon that is gone, or another copy than this installed one (`DaemonTarget`).
    static func fallbackNeedsRewrite() -> Bool {
        guard let agcod = targetDaemon else { return false }
        let plist = NSDictionary(contentsOf: fallbackPlist)
        if let type = plist?["ProcessType"] as? String, type != processType {
            AgtLog.shared.info("daemon LaunchAgent in the \(type) class: rewritten as \(processType)")
            return true
        }
        let registered = (plist?["ProgramArguments"] as? [String])?.first
        let resolved = registered.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let mine = agcod.resolvingSymlinksInPath().path
        let exists = resolved.map { FileManager.default.isExecutableFile(atPath: $0) } ?? false
        guard DaemonTarget.needsRewrite(registered: resolved, mine: mine, registeredExists: exists,
                                        home: FileManager.default.homeDirectoryForCurrentUser.path) else { return false }
        AgtLog.shared.info("daemon LaunchAgent pointed to \(registered ?? "nothing"): rewritten for \(mine)")
        return true
    }

    /// True when the app is signed with a Developer ID (a team identifier). Local and ad hoc signatures have none.
    static var signedWithDeveloperID: Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return false }
        return dict[kSecCodeInfoTeamIdentifier as String] is String
    }

    /// Moves the daemon from SMAppService to the LaunchAgent: unregisters the service first, so that launchd does not
    /// load two jobs under the same label, then writes and loads the plist.
    static func switchToLaunchAgent() -> (Mode, String?) {
        let s = service
        if s.status == .enabled || s.status == .requiresApproval {
            let sem = DispatchSemaphore(value: 0)
            s.unregister { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 10)
        }
        launchctl(["bootout", "gui/\(getuid())/\(AgtIdentity.daemonLabel)"])
        waitUntilUnloaded()
        UserDefaults.standard.removeObject(forKey: registeredForKey)
        let (mode, msg) = installFallback(reason: "")
        return mode == .launchctl ? (.launchctl, nil) : (mode, msg)
    }

    /// Standard, not Background: the Background class keeps the whole daemon at the lowest priority with throttled
    /// disk access, including the replies to the user's clicks (sleep, move, wake). Its own background work runs
    /// on `.utility` queues and its `claude -p` tasks at `.utility`, which macOS already puts behind the user's work.
    static let processType = "Standard"

    static func installFallback(reason: String) -> (Mode, String?) {
        guard let agcod = targetDaemon else { return (.none, reason) }
        let plist: [String: Any] = [
            "Label": AgtIdentity.daemonLabel,
            "ProgramArguments": [agcod.path],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": processType,
        ]
        do {
            try FileManager.default.createDirectory(at: fallbackPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: fallbackPlist)
            launchctl(["bootstrap", "gui/\(getuid())", fallbackPlist.path])
            return (.launchctl, L(format: "launchctl fallback (%@)", reason))
        } catch {
            return (.none, L(format: "fallback failed: %@", error.localizedDescription))
        }
    }

    /// Unregisters then re-registers the daemon (SMAppService), or reloads the fallback LaunchAgent.
    static func reregister() -> String {
        guard !bundleIsStale else { return L(format: "failed %@", staleMessage) }
        if FileManager.default.fileExists(atPath: fallbackPlist.path) {
            retireServiceForFallback()
            if fallbackNeedsRewrite() { let (mode, msg) = switchToLaunchAgent(); return summary(mode, msg) }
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

    /// Response of `--reregister-daemon`: without the `ok` prefix, `Launcher` exits with an error.
    static func summary(_ mode: Mode, _ msg: String?) -> String {
        mode == .none ? L(format: "failed %@", msg ?? "") : "ok \(mode.rawValue)" + (msg.map { " — \($0)" } ?? "")
    }

    /// Starts the daemon if its job is loaded but not running, and leaves a running one alone (`kickstart` without
    /// `-k`). launchd only restarts it after a failure (`KeepAlive` › `SuccessfulExit` false): a daemon stopped by a
    /// plain `kill` exits cleanly and stays down, and relaunching the app must bring it back (seen on 2026-12-02).
    /// Never loads the job: an installer may have unloaded it on purpose while it replaces the app.
    static func startIfStopped() {
        launchctl(["kickstart", "gui/\(getuid())/\(AgtIdentity.daemonLabel)"])
    }

    /// Restarts the daemon ("Relancer le démon" button).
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

    /// `launchctl` whose standard output is read (`print`).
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
