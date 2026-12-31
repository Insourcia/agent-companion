import AgtCore
import AppKit
import Carbon
import Foundation

/// Terminal driven to open, find and resume sessions: iTerm2, or macOS Terminal for those
/// without iTerm. `terminal.app` setting: `iterm`, `terminal`, or automatic (iTerm if installed).
public enum TerminalKind: String, Codable, Sendable, CaseIterable {
    case iterm, terminal

    public var bundleID: String { self == .iterm ? TerminalApps.iterm : TerminalApps.terminal }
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

/// Driving a terminal through AppleScript (spec §2.1, from the daemon): iTerm2 by default, or Terminal (`kind`).
/// The terminal is never launched for a mere read, and the "Automation" permission is
/// only requested on an explicit action (never by background loops).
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
        /// Terminal holding the tab: macOS Terminal identifiers start with `terminal-`.
        public var kind: TerminalKind { id.hasPrefix("terminal-") ? .terminal : .iterm }
    }

    public enum Permission: String, Codable, Sendable { case granted, denied, notDetermined = "a_demander", notRunning = "iterm_ferme", unknown }

    public init(kind: TerminalKind = .iterm) {
        self.kind = kind
        queue = DispatchQueue(label: "agcod.applescript.\(kind.rawValue)")
    }

    /// Last permission state read, and check in progress: `AEDeterminePermissionToAutomateTarget` can
    /// wait forever (24/11: the scan and snapshot queues got stuck in it, then 64 socket requests
    /// behind them, until the daemon froze). So the check runs on a separate thread, one at a time,
    /// and the caller only waits a bounded time; otherwise it gets the last known state.
    private let permLock = NSLock()
    private var permCache: (value: Permission, at: Date)?
    private var permInFlight = false
    private var permStartedAt = Date.distantPast
    /// How long a state read stays valid without rechecking (background loops ask for it every 5 s).
    static let permissionTTL: TimeInterval = 30

    public var isRunning: Bool {
        runningOverride ?? !NSRunningApplication.runningApplications(withBundleIdentifier: kind.bundleID).isEmpty
    }

    /// Tests: replace the running state and the Apple Events check (which cannot be made to hang on demand).
    var runningOverride: Bool?
    var probe: (@Sendable (_ ask: Bool) -> Permission)?

    /// Permission state, never showing the prompt if `ask` is false. Without `ask`, returns the state read less
    /// than 30 s ago, otherwise rechecks, waiting at most 2 s (beyond that: last known state, or `unknown`).
    /// With `ask` (explicit action), the prompt may show: the wait goes up to 2 min, time to answer.
    public func permission(ask: Bool = false) -> Permission {
        guard isRunning else { return .notRunning }
        if ask { return checkPermission(ask: true, wait: 120) ?? .unknown }
        permLock.lock()
        if let c = permCache, Date().timeIntervalSince(c.at) < Self.permissionTTL { permLock.unlock(); return c.value }
        let known = permCache?.value
        permLock.unlock()
        return checkPermission(ask: false, wait: 2) ?? known ?? .unknown
    }

    /// Check on a separate thread, awaited at most `wait` seconds; its result enters the cache even
    /// if it arrives later. nil: timeout exceeded, or a check without prompt is already running.
    func checkPermission(ask: Bool, wait: TimeInterval) -> Permission? {
        permLock.lock()
        // A check stuck for more than a minute does not prevent trying another one.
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
                case .notRunning: return L(format: "%@ is not running", app)
                case .denied: return L(format: "Automation of %@ denied (System Settings › Privacy › Automation)", app)
                default: return L(format: "Automation of %@ not allowed yet", app)
                }
            case .script(let m): return "AppleScript : \(m)"
            case .timedOut(let m): return m
            }
        }
    }

    /// Runs a script on the AppleScript queue, through a time-limited `osascript` subprocess.
    /// `NSAppleScript` in the daemon launched by launchd can wait forever for iTerm's reply
    /// (seen at milestone 3); the automation permission follows the responsible process, hence the daemon.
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
            // Read in parallel: an output larger than the pipe buffer would block osascript.
            var out = Data(), err = Data()
            let readers = DispatchGroup()
            DispatchQueue.global().async(group: readers) { out = output.fileHandleForReading.readDataToEndOfFile() }
            DispatchQueue.global().async(group: readers) { err = errors.fileHandleForReading.readDataToEndOfFile() }
            if done.wait(timeout: .now() + timeout) == .timedOut {
                p.terminate()
                _ = done.wait(timeout: .now() + 2)
                throw Failure.timedOut(L(format: "%@ did not respond within %lld s", kind.name, Int64(timeout)))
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

    /// Runs a script if permission is granted; on an explicit action (`ask`), the prompt may show.
    public func runAllowed(_ source: String, ask: Bool, timeout: TimeInterval = 15) throws -> String {
        let p = permission(ask: ask)
        if p == .granted || (ask && p == .unknown) { return try run(source, timeout: timeout) }
        throw Failure.notAllowed(p, app: kind.name)
    }

    /// List of the terminal's tabs (no prompt shown): empty if the terminal is closed or permission
    /// denied; nil if it could not be read (permission unknown, script failed or too slow), so that
    /// the caller keeps the previous list rather than losing the tabs.
    public func sessionsIfAllowed() -> [Tab]? { readTabs()?.tabs }

    /// Same read, plus whether the list can be trusted to be complete: true when the script ran or the terminal is
    /// not running (it has no tab), false when the permission is missing (the empty list says nothing about tabs).
    public func readTabs() -> (tabs: [Tab], complete: Bool)? {
        switch permission(ask: false) {
        case .granted:
            // Background read: short timeout, so that a user action does not wait long for it on the queue.
            guard let out = try? run(kind.listSessions(), timeout: 5) else { return nil }
            return (Scripts.parseSessions(out), true)
        case .unknown: return nil
        case .notRunning: return ([], true)
        default: return ([], false)
        }
    }

    /// tty of the frontmost tab, when this terminal is the active application; nil otherwise (terminal closed,
    /// in the background, no permission or reply too slow). Never asks for permission.
    /// Used to avoid notifying about a session the user is looking at, and to know that a finished turn was seen.
    public func frontTTY() -> String? {
        guard isRunning, Self.frontmostBundleID() == kind.bundleID, permission(ask: false) == .granted,
              let out = try? run(kind == .iterm ? Scripts.frontTTY : TerminalScripts.frontTTY, timeout: 2) else { return nil }
        return out.isEmpty ? nil : out
    }

    /// Frontmost application, from the first normal window in the on-screen window list (front
    /// to back). No permission, no Apple Event: the daemon uses it to run `osascript` only
    /// when a terminal is in front. `NSWorkspace.frontmostApplication` is not reliable in a
    /// daemon without an application event loop.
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

/// AppleScript sources. Kept separate so that the CLI can run them itself through `osascript` when the
/// daemon does not have permission yet (fallback noted in docs/ecarts-spec.md).
public enum Scripts {
    /// `tab` denotes iTerm's tab class inside the `tell` block: the separator goes through a variable.
    /// Properties read in bulk, one list per window (`… of every session of every tab of w`): one Apple Event
    /// round trip per property and per tab took 4 to 9 s with about sixty tabs, and everything that
    /// waits for the live session scan (open, wake, sleep, rooms) stayed blocked behind it.
    /// A window with no readable tab (profile window, preferences) is skipped.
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

    /// tty of the active session of the active window, if iTerm is the frontmost application (empty otherwise).
    public static let frontTTY = """
    tell application "iTerm2"
      if not frontmost then return ""
      return tty of current session of current window
    end tell
    """

    /// Brings to the front the tab holding iTerm session `id`.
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

    /// Brings to the front the iTerm session whose tty is `tty`.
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

    /// Types text without Enter into the tty's tab, only if it is back at the shell prompt
    /// (`is at shell prompt` requires iTerm's shell integration), like `ccsleep`.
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

    /// Runs a command in the tty's tab, only if it is back at the shell prompt: ^U first clears whatever was typed
    /// on the line. Same outputs as `typeAtPrompt`.
    public static func runAtPrompt(tty: String, text: String) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is \(q(tty)) then
                  if not (is at shell prompt of s) then return "pas a l'invite"
                  tell s to write text (character id 21) newline no
                  tell s to write text \(q(text))
                  return "ok"
                end if
              end repeat
            end repeat
          end repeat
          return "absent"
        end tell
        """
    }

    /// Returns "changed" unless `text` ends the last line of the screen held in the variable `c`. The lines below the
    /// prompt come back from iTerm as a single space, not empty.
    public static func checkTyped(_ text: String) -> String {
        """
        set ls to paragraphs of c
        set lastLine to ""
        ignoring white space
          repeat with i from (count of ls) to 1 by -1
            if (item i of ls) is not "" then
              set lastLine to item i of ls
              exit repeat
            end if
          end repeat
        end ignoring
        -- Two spaces: the end of the line, or a right-hand prompt after the command.
        if (lastLine & "  ") does not contain \(q(text + "  ")) then return "changed"
        """
    }

    /// Presses Enter in the tty's tab when `text`, typed there earlier by `typeAtPrompt`, is still alone on the last line:
    /// "ok", otherwise "changed" (the tab was used since), "pas a l'invite" or "absent". Nothing comes to the front.
    public static func submitTyped(tty: String, text: String) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is \(q(tty)) then
                  if not (is at shell prompt of s) then return "pas a l'invite"
                  -- Copied first: iTerm refuses `paragraphs of (contents of s)` (-1700).
                  set c to contents of s
                  \(checkTyped(text))
                  tell s to write text ""
                  return "ok"
                end if
              end repeat
            end repeat
          end repeat
          return "absent"
        end tell
        """
    }

    /// Runs `body` on the iTerm session `s` whose tty is `tty`, without bringing it to the front.
    private static func inTab(tty: String, _ body: String) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is \(q(tty)) then
                  \(body)
                end if
              end repeat
            end repeat
          end repeat
          return "absent"
        end tell
        """
    }

    /// Visible text of the tty's tab, or "absent".
    public static func screen(tty: String) -> String { inTab(tty: tty, "return contents of s") }

    /// Types `keys` in the tty's tab, whatever runs there, without adding a Return. Control characters go by code.
    public static func type(tty: String, keys: String) -> String {
        var parts: [String] = [], plain = ""
        for u in keys.unicodeScalars {
            if u.value >= 32 && u.value != 127 { plain.unicodeScalars.append(u); continue }
            if !plain.isEmpty { parts.append(q(plain)); plain = "" }
            parts.append("(character id \(u.value))")
        }
        if !plain.isEmpty { parts.append(q(plain)) }
        return inTab(tty: tty, "tell s to write text (\(parts.joined(separator: " & "))) newline no\n          return \"ok\"")
    }

    /// Opens a tab (in the current window, or a new window) and runs or types a command in it.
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

/// AppleScript sources for macOS Terminal. Same outputs as `Scripts` for iTerm: `focus` returns "ok" or
/// "absent". Terminal has neither sessions in tabs nor a "shell prompt": no `typeAtPrompt`, and a
/// new tab is a new window (`do script`), since a tab cannot be opened without accessibility.
public enum TerminalScripts {
    /// Same format as `Scripts.listSessions`: window, tab, id, tty, title.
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

    /// tty of the selected tab of the front window, if Terminal is the frontmost application (empty otherwise).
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
