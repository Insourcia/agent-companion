import AgtCore
import AppKit
import Carbon
import Foundation

/// Terminal piloté pour ouvrir, retrouver et reprendre les sessions : iTerm2, ou le Terminal de macOS pour qui
/// n'a pas iTerm. Réglage `terminal.app` : `iterm`, `terminal`, ou automatique (iTerm s'il est installé).
public enum TerminalKind: String, Codable, Sendable, CaseIterable {
    case iterm, terminal

    public var bundleID: String { self == .iterm ? "com.googlecode.iterm2" : "com.apple.Terminal" }
    public var name: String { self == .iterm ? "iTerm2" : "Terminal" }
    public var isInstalled: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil }

    public static func resolve(_ setting: String?) -> TerminalKind {
        if let s = setting, let k = TerminalKind(rawValue: s) { return k }
        return TerminalKind.iterm.isInstalled ? .iterm : .terminal
    }

    public func listSessions() -> String { self == .iterm ? Scripts.listSessions : TerminalScripts.listSessions }
    public func focus(tty: String) -> String { self == .iterm ? Scripts.focus(tty: tty) : TerminalScripts.focus(tty: tty) }
    public func newTab(command: String) -> String { self == .iterm ? Scripts.newTab(command: command) : TerminalScripts.newTab(command: command) }
}

/// Pilotage d'un terminal par AppleScript (spec §2.1, depuis le démon) : iTerm2 par défaut, ou Terminal (`kind`).
/// Le terminal n'est jamais lancé pour une simple lecture, et l'autorisation « Automatisation » n'est
/// demandée que sur une action explicite (jamais par les boucles de fond).
public final class ITerm: @unchecked Sendable {
    public static let bundleID = TerminalKind.iterm.bundleID
    public let kind: TerminalKind
    let queue: DispatchQueue

    public struct Tab: Sendable, Hashable, Codable {
        public var window: Int
        public var tab: Int
        public var id: String
        public var tty: String?
        public var name: String?
        /// Terminal qui porte l'onglet : les identifiants du Terminal de macOS commencent par `terminal-`.
        public var kind: TerminalKind { id.hasPrefix("terminal-") ? .terminal : .iterm }
    }

    public enum Permission: String, Codable, Sendable { case granted, denied, notDetermined = "a_demander", notRunning = "iterm_ferme", unknown }

    public init(kind: TerminalKind = .iterm) {
        self.kind = kind
        queue = DispatchQueue(label: "agcod.applescript.\(kind.rawValue)")
    }

    /// Dernier état d'autorisation lu, et vérification en cours : `AEDeterminePermissionToAutomateTarget` peut
    /// attendre sans fin (24/11 : les files du relevé et des instantanés y sont restées, puis 64 requêtes du socket
    /// derrière elles, jusqu'à figer le démon). La vérification tourne donc sur un fil à part, une seule à la fois,
    /// et l'appelant n'attend qu'un temps borné ; sinon il reçoit le dernier état connu.
    private let permLock = NSLock()
    private var permCache: (value: Permission, at: Date)?
    private var permInFlight = false
    private var permStartedAt = Date.distantPast
    /// Durée pendant laquelle un état lu sert sans revérifier (les boucles de fond le demandent toutes les 5 s).
    static let permissionTTL: TimeInterval = 30

    public var isRunning: Bool {
        runningOverride ?? !NSRunningApplication.runningApplications(withBundleIdentifier: kind.bundleID).isEmpty
    }

    /// Tests : remplacent l'état lancé et la vérification Apple Events (qu'on ne sait pas figer à la demande).
    var runningOverride: Bool?
    var probe: (@Sendable (_ ask: Bool) -> Permission)?

    /// État de l'autorisation, sans jamais afficher la demande si `ask` est faux. Sans `ask`, rend l'état lu il y a
    /// moins de 30 s, sinon revérifie en attendant au plus 2 s (au-delà : dernier état connu, ou `unknown`).
    /// Avec `ask` (action explicite), la demande peut s'afficher : l'attente va jusqu'à 2 min, le temps de répondre.
    public func permission(ask: Bool = false) -> Permission {
        guard isRunning else { return .notRunning }
        if ask { return checkPermission(ask: true, wait: 120) ?? .unknown }
        permLock.lock()
        if let c = permCache, Date().timeIntervalSince(c.at) < Self.permissionTTL { permLock.unlock(); return c.value }
        let known = permCache?.value
        permLock.unlock()
        return checkPermission(ask: false, wait: 2) ?? known ?? .unknown
    }

    /// Vérification sur un fil à part, attendue au plus `wait` secondes ; son résultat entre dans le cache même
    /// s'il arrive après. nil : délai dépassé, ou une vérification sans demande est déjà en cours.
    func checkPermission(ask: Bool, wait: TimeInterval) -> Permission? {
        permLock.lock()
        // Une vérification restée bloquée plus d'une minute n'empêche pas d'en tenter une autre.
        if permInFlight && !ask && Date().timeIntervalSince(permStartedAt) < 60 { permLock.unlock(); return nil }
        permInFlight = true
        permStartedAt = Date()
        permLock.unlock()
        let result = PermissionBox()
        let bundleID = kind.bundleID, probe = self.probe
        Thread.detachNewThread { [weak self] in
            let p = probe?(ask) ?? Self.determinePermission(bundleID: bundleID, ask: ask)
            result.set(p)
            guard let self else { return }
            self.permLock.lock()
            self.permCache = (p, Date())
            self.permInFlight = false
            self.permLock.unlock()
        }
        return result.wait(timeout: wait)
    }

    static func determinePermission(bundleID: String, ask: Bool) -> Permission {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        guard var desc = target.aeDesc?.pointee else { return .unknown }
        let status = AEDeterminePermissionToAutomateTarget(&desc, typeWildCard, typeWildCard, ask)
        switch status {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
        default: return .unknown
        }
    }

    final class PermissionBox: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var value: Permission?
        func set(_ p: Permission) { lock.withLock { value = p }; done.signal() }
        func wait(timeout: TimeInterval) -> Permission? {
            guard done.wait(timeout: .now() + timeout) == .success else { return nil }
            return lock.withLock { value }
        }
    }

    public enum Failure: Error, CustomStringConvertible {
        case notAllowed(Permission, app: String = "iTerm2"), script(String), timedOut(String)
        public var description: String {
            switch self {
            case .notAllowed(let p, let app):
                switch p {
                case .notRunning: return L(format: "%@ n'est pas lancé", app)
                case .denied: return L(format: "Automatisation de %@ refusée (Réglages Système › Confidentialité › Automatisation)", app)
                default: return L(format: "Automatisation de %@ pas encore autorisée", app)
                }
            case .script(let m): return "AppleScript : \(m)"
            case .timedOut(let m): return m
            }
        }
    }

    /// Exécute un script sur la file AppleScript, par un sous-processus `osascript` limité dans le temps.
    /// `NSAppleScript` dans le démon lancé par launchd peut attendre sans fin la réponse d'iTerm
    /// (constaté au jalon 3) ; l'autorisation d'automatisation suit le processus responsable, donc le démon.
    public func run(_ source: String, timeout: TimeInterval = 15) throws -> String {
        try queue.sync {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-"]
            var env = ProcessInfo.processInfo.environment
            env["LANG"] = "en_US.UTF-8"
            p.environment = env
            let input = Pipe(), output = Pipe(), errors = Pipe()
            p.standardInput = input; p.standardOutput = output; p.standardError = errors
            let done = DispatchSemaphore(value: 0)
            p.terminationHandler = { _ in done.signal() }
            do { try p.run() } catch { throw Failure.script("osascript : \(error)") }
            input.fileHandleForWriting.write(Data(source.utf8))
            try? input.fileHandleForWriting.close()
            // Lecture en parallèle : une sortie plus grande que le tampon du tube bloquerait osascript.
            var out = Data(), err = Data()
            let readers = DispatchGroup()
            DispatchQueue.global().async(group: readers) { out = output.fileHandleForReading.readDataToEndOfFile() }
            DispatchQueue.global().async(group: readers) { err = errors.fileHandleForReading.readDataToEndOfFile() }
            if done.wait(timeout: .now() + timeout) == .timedOut {
                p.terminate()
                _ = done.wait(timeout: .now() + 2)
                throw Failure.timedOut(L(format: "%@ n'a pas répondu en %lld s", kind.name, Int64(timeout)))
            }
            readers.wait()
            if p.terminationStatus != 0 {
                throw Failure.script(String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            var s = String(decoding: out, as: UTF8.self)
            if s.hasSuffix("\n") { s.removeLast() }
            return s
        }
    }

    /// Exécute un script si l'autorisation est accordée ; sur action explicite (`ask`), la demande peut s'afficher.
    public func runAllowed(_ source: String, ask: Bool, timeout: TimeInterval = 15) throws -> String {
        let p = permission(ask: ask)
        if p == .granted || (ask && p == .unknown) { return try run(source, timeout: timeout) }
        throw Failure.notAllowed(p, app: kind.name)
    }

    /// Liste des onglets du terminal (aucune demande affichée) : vide si le terminal est fermé ou l'autorisation
    /// refusée ; nil si elle n'a pas pu être lue (autorisation inconnue, script en échec ou trop lent), pour que
    /// l'appelant garde la liste précédente plutôt que de perdre les onglets.
    public func sessionsIfAllowed() -> [Tab]? {
        switch permission(ask: false) {
        case .granted:
            // Lecture de fond : délai court, pour qu'une action de l'utilisateur ne l'attende pas longtemps sur la file.
            guard let out = try? run(kind.listSessions(), timeout: 5) else { return nil }
            return Scripts.parseSessions(out)
        case .unknown: return nil
        default: return []
        }
    }

    /// tty de l'onglet au premier plan, quand ce terminal est l'application active ; nil sinon (terminal fermé,
    /// en arrière-plan, autorisation absente ou réponse trop lente). Jamais de demande d'autorisation.
    /// Sert à ne pas notifier une session qu'on a sous les yeux, et à savoir qu'un tour fini a été vu.
    public func frontTTY() -> String? {
        guard isRunning, Self.frontmostBundleID() == kind.bundleID, permission(ask: false) == .granted,
              let out = try? run(kind == .iterm ? Scripts.frontTTY : TerminalScripts.frontTTY, timeout: 2) else { return nil }
        return out.isEmpty ? nil : out
    }

    /// Application au premier plan, d'après la première fenêtre normale de la liste des fenêtres à l'écran (de
    /// devant vers l'arrière). Aucune autorisation, aucun Apple Event : le démon s'en sert pour ne lancer
    /// `osascript` que si un terminal est devant. `NSWorkspace.frontmostApplication` n'est pas fiable dans un
    /// démon sans boucle d'événements d'application.
    public static func frontmostBundleID() -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t else { continue }
            return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
        return nil
    }

    public func sessions(ask: Bool) throws -> [Tab] {
        Scripts.parseSessions(try runAllowed(kind.listSessions(), ask: ask))
    }
}

/// Textes AppleScript. Séparés pour que le CLI puisse les exécuter lui-même par `osascript` quand le
/// démon n'a pas encore l'autorisation (repli noté dans docs/ecarts-spec.md).
public enum Scripts {
    /// `tab` désigne la classe d'onglet d'iTerm dans le bloc `tell` : le séparateur passe par une variable.
    /// Propriétés lues en bloc, une liste par fenêtre (`… of every session of every tab of w`) : un aller-retour
    /// Apple Event par propriété et par onglet prenait 4 à 9 s avec une soixantaine d'onglets, et tout ce qui
    /// attend le relevé des sessions vivantes (ouvrir, réveiller, endormir, les salles) restait bloqué derrière.
    /// Une fenêtre sans onglet lisible (fenêtre de profil, préférences) est sautée.
    public static let listSessions = """
    set sep to ASCII character 9
    tell application "iTerm2"
      set out to ""
      repeat with k from 1 to count of windows
        set w to window k
        try
          set wi to id of w
          set uids to unique id of every session of every tab of w
          set ttys to tty of every session of every tab of w
          set nms to name of every session of every tab of w
          repeat with ti from 1 to count of uids
            set tu to item ti of uids
            set tt to item ti of ttys
            set tn to item ti of nms
            repeat with si from 1 to count of tu
              set out to out & wi & sep & ti & sep & (item si of tu) & sep & (item si of tt) & sep & (item si of tn) & linefeed
            end repeat
          end repeat
        end try
      end repeat
      return out
    end tell
    """

    public static func parseSessions(_ out: String) -> [ITerm.Tab] {
        out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 4, let w = Int(f[0]), let t = Int(f[1]) else { return nil }
            return ITerm.Tab(window: w, tab: t, id: f[2], tty: f[3].isEmpty ? nil : f[3], name: f.count > 4 ? f[4] : nil)
        }
    }

    public static func q(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// tty de la session active de la fenêtre active, si iTerm est l'application au premier plan (sinon vide).
    public static let frontTTY = """
    tell application "iTerm2"
      if not frontmost then return ""
      return tty of current session of current window
    end tell
    """

    /// Met au premier plan l'onglet qui porte la session iTerm `id`.
    public static func focus(sessionID id: String) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if unique id of s is \(q(id)) then
                  select w
                  tell t to select
                  tell s to select
                  activate
                  return "ok"
                end if
              end repeat
            end repeat
          end repeat
          return "absent"
        end tell
        """
    }

    /// Met au premier plan la session iTerm dont le tty est `tty`.
    public static func focus(tty: String) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is \(q(tty)) then
                  select w
                  tell t to select
                  tell s to select
                  activate
                  return "ok"
                end if
              end repeat
            end repeat
          end repeat
          return "absent"
        end tell
        """
    }

    /// Tape un texte sans Entrée dans l'onglet du tty, seulement s'il est revenu à l'invite du shell
    /// (`is at shell prompt` exige l'intégration shell d'iTerm), comme `ccsleep`.
    public static func typeAtPrompt(tty: String, text: String) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is \(q(tty)) then
                  if not (is at shell prompt of s) then return "pas a l'invite"
                  tell s to write text \(q(text)) newline no
                  return "ok"
                end if
              end repeat
            end repeat
          end repeat
          return "absent"
        end tell
        """
    }

    /// Ouvre un onglet (dans la fenêtre courante, ou une nouvelle fenêtre) et y lance ou tape une commande.
    public static func newTab(command: String, execute: Bool = true) -> String {
        """
        tell application "iTerm2"
          activate
          if (count of windows) is 0 then
            set w to (create window with default profile)
          else
            set w to current window
            tell w to create tab with default profile
          end if
          tell current session of w
            write text \(q(command))\(execute ? "" : " newline no")
            return unique id
          end tell
        end tell
        """
    }
}

/// Textes AppleScript du Terminal de macOS. Mêmes sorties que `Scripts` pour iTerm : `focus` rend « ok » ou
/// « absent ». Terminal n'a ni sessions dans les onglets ni « invite du shell » : pas de `typeAtPrompt`, et un
/// nouvel onglet est une nouvelle fenêtre (`do script`), faute d'ouvrir un onglet sans l'accessibilité.
public enum TerminalScripts {
    /// Même format que `Scripts.listSessions` : fenêtre, onglet, identifiant, tty, titre.
    public static let listSessions = """
    set sep to ASCII character 9
    tell application "Terminal"
      set out to ""
      repeat with w in windows
        set wi to id of w
        set ti to 0
        repeat with t in tabs of w
          set ti to ti + 1
          set out to out & wi & sep & ti & sep & ("terminal-" & wi & "-" & ti) & sep & (tty of t) & sep & (custom title of t) & linefeed
        end repeat
      end repeat
      return out
    end tell
    """

    public static func focus(tty: String) -> String {
        """
        tell application "Terminal"
          repeat with w in windows
            repeat with t in tabs of w
              if tty of t is \(Scripts.q(tty)) then
                set selected of t to true
                set index of w to 1
                activate
                return "ok"
              end if
            end repeat
          end repeat
          return "absent"
        end tell
        """
    }

    /// tty de l'onglet choisi de la fenêtre de devant, si Terminal est l'application au premier plan (sinon vide).
    public static let frontTTY = """
    tell application "Terminal"
      if not frontmost then return ""
      return tty of selected tab of front window
    end tell
    """

    public static func newTab(command: String) -> String {
        """
        tell application "Terminal"
          activate
          set t to do script \(Scripts.q(command))
          return tty of t
        end tell
        """
    }
}
