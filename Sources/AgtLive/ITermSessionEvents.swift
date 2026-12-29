import AgtCore
import Foundation

/// iTerm2's layout, pushed by its API on every change of windows, tabs or panes.
///
/// Why: iTerm2 keeps a closed tab's process alive for Undo Close (`Session Close Undo Timeout`, 10 minutes on the
/// author's Mac), so neither the process table nor Claude Code's registry says the tab is gone. Without this,
/// only the periodic tab read (`TabWatch`, every 30 s and confirmed 5 s later) noticed it. `NOTIFY_ON_TERMINATE_SESSION`
/// does not help: measured on 2026-12-20, iTerm2 3.7.9 does not post it for an undoable close. It does post
/// `NOTIFY_ON_LAYOUT_CHANGE` within a quarter of a second, with the full list of its sessions.
///
/// The connection needs a cookie from AppleScript, so it only opens while the daemon already holds the automation
/// permission for iTerm2: it never asks for it. Any failure falls back to the periodic read.
public final class ITermSessionEvents: @unchecked Sendable {
    let iterm: ITerm
    /// iTerm2 session ids (AppleScript `unique id`) of every session shown in a tab, split pane or floating pane.
    public var onLayout: ((Set<String>) -> Void)?
    /// iTerm2 session id of the active pane of the selected tab of the current window, each time it changes.
    public var onFocus: ((String?) -> Void)?
    /// What the user has in front of them, each time it changes: unlike `onFocus`, nothing while another application is.
    public var onShown: ((Shown) -> Void)?
    /// Background colours of that pane, each time they change.
    public var onTheme: ((ITermTheme) -> Void)?

    /// Windows, tabs and sessions of the last list received, and the last focus state (reader thread only).
    private var windows: [Window] = []
    private var focus = Focus()
    private var lastFocused: String??
    private var lastShown: Shown?
    private var lastTheme: ITermTheme?

    /// The open connection, reused to bring a session to the front: one message instead of an AppleScript scan.
    private let lock = NSLock()
    private var connection: ITermAPIConnection?
    private var nextID: Int64 = 100
    private var pending: [Int64: (done: DispatchSemaphore, status: UInt64?)] = [:]

    public init(iterm: ITerm) { self.iterm = iterm }

    /// Selects iTerm2 session `id` (AppleScript `unique id`), its tab and its window, and activates iTerm2.
    /// False when the API is not connected, the session is unknown to iTerm2, or no answer came within `timeout`:
    /// the caller then falls back to AppleScript.
    ///
    /// Why: going to a tab through AppleScript means an `osascript` process and a scan of every tab; measured on
    /// 2026-12-21 with 66 tabs, 0.18 to 0.48 s before anything moved. The API answers in under a millisecond.
    public func activate(sessionID id: String, timeout: TimeInterval = 1) -> Bool {
        lock.lock()
        guard let c = connection else { lock.unlock(); return false }
        let rid = nextID; nextID += 1
        let done = DispatchSemaphore(value: 0)
        pending[rid] = (done, nil)
        lock.unlock()
        defer { lock.lock(); pending[rid] = nil; lock.unlock() }
        do { try c.send(Self.activate(id: rid, sessionID: id)) } catch { return false }
        guard done.wait(timeout: .now() + timeout) == .success else { return false }
        lock.lock(); defer { lock.unlock() }
        return pending[rid]?.status == 0
    }

    private func answered(_ id: Int64, status: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard let p = pending[id] else { return }
        pending[id] = (p.done, status)
        p.done.signal()
    }

    private func connected(_ c: ITermAPIConnection?) {
        lock.lock(); defer { lock.unlock() }
        connection = c
        // A connection lost while a request waited: its answer will not come.
        if c == nil { for p in pending.values { p.done.signal() } }
    }

    public func start() {
        let t = Thread { [self] in run() }
        t.name = "agcod.iterm-events"
        t.qualityOfService = .utility
        t.start()
    }

    private func run() {
        var delay: TimeInterval = 5
        var lastError = ""
        while true {
            if iterm.isRunning, FileManager.default.fileExists(atPath: ITermAPI.socketPath),
               iterm.permission(ask: false) == .granted {
                do {
                    let cookie = try iterm.run(ITermAPI.cookieScript(appName: "Agent Companion"), timeout: 10)
                    let c = try ITermAPIConnection(cookieAndKey: cookie)
                    try c.send(Self.subscribe(id: 1, type: Self.layoutChange))
                    try c.send(Self.subscribe(id: 2, type: Self.focusChange))
                    try c.send(ITermAPI.request(id: 3, field: 106, []))
                    try c.send(Self.focusRequest(id: 4))
                    c.setReadTimeout(0)
                    connected(c)
                    AgtLog.shared.info("iTerm : fermetures d'onglets suivies en direct")
                    lastError = ""
                    delay = 5
                    while true {
                        let msg = try c.next()
                        if let list = Self.windowList(msg) {
                            windows = list
                            publishFocus()
                        }
                        if let sessions = Self.layout(msg) { onLayout?(sessions) }
                        // A focus notification says what changed, not the whole picture: the full state is asked for.
                        else if Self.isFocusChange(msg) { try c.send(Self.focusRequest(id: 4)) }
                        else if let f = Self.focusState(msg) {
                            focus = f; publishFocus()
                            // Asked for on every focus change, even to the same pane: closing iTerm2's settings, where
                            // the colours are edited, is one.
                            if let id = Self.focusedSession(windows: windows, focus: focus) {
                                try c.send(Self.themeRequest(id: 5, sessionID: id))
                            }
                        }
                        else if let t = Self.theme(msg) {
                            if t != lastTheme { lastTheme = t; onTheme?(t) }
                        }
                        else if let (id, status) = Self.activateResponse(msg) { answered(id, status: status) }
                    }
                } catch {
                    connected(nil)
                    windows = []; focus = Focus()
                    publishFocus()
                    publish(.unknown)
                    // Once per distinct failure: iTerm quitting or its API turned off would otherwise fill the log.
                    let e = "\(error)"
                    if e != lastError { AgtLog.shared.warn("iTerm : événements de session indisponibles : \(e)"); lastError = e }
                }
            }
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 2, 300)
        }
    }

    private func publishFocus() {
        let id = Self.focusedSession(windows: windows, focus: focus)
        if lastFocused != .some(id) { lastFocused = .some(id); onFocus?(id) }
        publish(focus.active ? id.map(Shown.session) ?? .nothing : .nothing)
    }

    private func publish(_ s: Shown) {
        if s == lastShown { return }
        lastShown = s
        onShown?(s)
    }

    public enum Shown: Equatable, Sendable {
        /// The API is not connected: nobody knows.
        case unknown
        /// Another application is in front, or iTerm2 has no terminal window.
        case nothing
        /// iTerm2 is in front, on this session (AppleScript `unique id`).
        case session(String)
    }

    static let layoutChange: UInt64 = 8
    static let focusChange: UInt64 = 9

    struct Window: Equatable { var id: String; var tabs: [Tab] }
    struct Tab: Equatable { var id: String; var sessions: Set<String> }
    /// What `FocusResponse` says: whether iTerm2 is the front application, the current window, the selected tab of each
    /// window, the active session of each tab.
    struct Focus: Equatable { var active = false; var window: String?; var tabs = Set<String>(); var sessions = Set<String>() }

    static func focusRequest(id: Int64) -> [UInt8] { ITermAPI.request(id: id, field: 117, []) }

    /// `ClientOriginatedMessage { id; get_profile_property_request (110) { session 1; repeated keys 2 } }`.
    static func themeRequest(id: Int64, sessionID: String) -> [UInt8] {
        ITermAPI.request(id: id, field: 110, ITermAPI.field(1, string: sessionID)
            + ITermTheme.keys.flatMap { ITermAPI.field(2, string: $0) })
    }

    /// `get_profile_property_response (110) { status 1; repeated properties 3 { key 1; json_value 2 } }`; nil for any
    /// other message, or a session without a readable background.
    static func theme(_ msg: [UInt8]) -> ITermTheme? {
        guard let r = ITermAPI.bytes(msg, 110) else { return nil }
        var properties: [String: String] = [:]
        for (n, v) in ITermAPI.fields(r) where n == 3 {
            guard case .bytes(let p) = v, let key = ITermAPI.bytes(p, 1), let value = ITermAPI.bytes(p, 2) else { continue }
            properties[String(decoding: key, as: UTF8.self)] = String(decoding: value, as: UTF8.self)
        }
        return ITermTheme(properties: properties)
    }

    /// The selected tab of the current window, then its active session. Nil when iTerm2 has no terminal window.
    static func focusedSession(windows: [Window], focus: Focus) -> String? {
        let w = windows.first { $0.id == focus.window } ?? (windows.count == 1 ? windows[0] : nil)
        guard let tab = w?.tabs.first(where: { focus.tabs.contains($0.id) }) else { return nil }
        return tab.sessions.first { focus.sessions.contains($0) } ?? (tab.sessions.count == 1 ? tab.sessions.first : nil)
    }

    /// `ServerOriginatedMessage.notification (1000) .focus_changed_notification (9)`.
    static func isFocusChange(_ msg: [UInt8]) -> Bool {
        ITermAPI.bytes(msg, 1000).flatMap { ITermAPI.bytes($0, 9) } != nil
    }

    /// `ServerOriginatedMessage.focus_response (117) { repeated notifications 1 }`, each one of `application_active 1`,
    /// `window 2 { window_status 1; window_id 2 }`, `selected_tab 3` or `session 4`; nil for any other message.
    static func focusState(_ msg: [UInt8]) -> Focus? {
        guard let r = ITermAPI.bytes(msg, 117) else { return nil }
        var f = Focus()
        for (n, v) in ITermAPI.fields(r) where n == 1 {
            guard case .bytes(let item) = v else { continue }
            for (k, x) in ITermAPI.fields(item) {
                if k == 1, case .varint(let y) = x { f.active = y != 0 }
                guard case .bytes(let b) = x else { continue }
                switch k {
                case 2:
                    var status: UInt64 = 0
                    for (i, s) in ITermAPI.fields(b) where i == 1 { if case .varint(let y) = s { status = y } }
                    // 0: key window; 1: current, another kind of window being key; 2: no longer key.
                    if status < 2, let id = ITermAPI.bytes(b, 2) { f.window = String(decoding: id, as: UTF8.self) }
                case 3: f.tabs.insert(String(decoding: b, as: UTF8.self))
                case 4: f.sessions.insert(String(decoding: b, as: UTF8.self))
                default: break
                }
            }
        }
        return f
    }

    /// `ClientOriginatedMessage { id; activate_request (114) { session_id 3; order_window_front 4; select_tab 5;
    /// select_session 6; activate_app 7 { ignoring_other_apps 2 } } }`.
    static func activate(id: Int64, sessionID: String) -> [UInt8] {
        ITermAPI.request(id: id, field: 114, ITermAPI.field(3, string: sessionID) + ITermAPI.field(4, varint: 1)
            + ITermAPI.field(5, varint: 1) + ITermAPI.field(6, varint: 1) + ITermAPI.field(7, bytes: ITermAPI.field(2, varint: 1)))
    }

    /// Request id and status of `ServerOriginatedMessage { id 1; activate_response (114) { status 1 } }`; an absent
    /// status is OK (0). Nil for any other message.
    static func activateResponse(_ msg: [UInt8]) -> (Int64, UInt64)? {
        guard let r = ITermAPI.bytes(msg, 114) else { return nil }
        var id: Int64?
        for (n, v) in ITermAPI.fields(msg) where n == 1 { if case .varint(let x) = v { id = Int64(bitPattern: x) } }
        guard let id else { return nil }
        var status: UInt64 = 0
        for (n, v) in ITermAPI.fields(r) where n == 1 { if case .varint(let x) = v { status = x } }
        return (id, status)
    }

    /// `ClientOriginatedMessage { id; notification_request (103) { subscribe 2 = true; notification_type 3 } }`.
    /// No session (field 1): the layout notification is posted for every change.
    static func subscribe(id: Int64, type: UInt64) -> [UInt8] {
        ITermAPI.request(id: id, field: 103, ITermAPI.field(2, varint: 1) + ITermAPI.field(3, varint: type))
    }

    /// Session ids of a layout notification; nil for any other message. Buried sessions are left out: like a closed
    /// tab, they have no tab to go to (the AppleScript tab read does not list them either).
    static func layout(_ msg: [UInt8]) -> Set<String>? {
        guard ITermAPI.bytes(msg, 1000).flatMap({ ITermAPI.bytes($0, 8) }) != nil else { return nil }
        return Set((windowList(msg) ?? []).flatMap { $0.tabs.flatMap(\.sessions) })
    }

    /// Windows of a `ListSessionsResponse`, pushed in `notification (1000) .layout_changed_notification (8)
    /// .list_sessions_response (1)` or answered in `list_sessions_response (106)`; nil for any other message.
    static func windowList(_ msg: [UInt8]) -> [Window]? {
        let list: [UInt8]
        if let l = ITermAPI.bytes(msg, 106) { list = l }
        else if let change = ITermAPI.bytes(msg, 1000).flatMap({ ITermAPI.bytes($0, 8) }) { list = ITermAPI.bytes(change, 1) ?? [] }
        else { return nil }
        func string(_ b: [UInt8]?) -> String { b.map { String(decoding: $0, as: UTF8.self) } ?? "" }
        var out: [Window] = []
        for (wNum, window) in ITermAPI.fields(list) where wNum == 1 {
            guard case .bytes(let w) = window else { continue }
            var win = Window(id: string(ITermAPI.bytes(w, 2)), tabs: [])
            for (tNum, tab) in ITermAPI.fields(w) where tNum == 1 {
                guard case .bytes(let t) = tab else { continue }
                var ids = Set<String>()
                func summary(_ s: [UInt8]) { if let id = ITermAPI.bytes(s, 1) { ids.insert(string(id)) } }
                func tree(_ node: [UInt8]) {
                    for (num, link) in ITermAPI.fields(node) where num == 2 {
                        guard case .bytes(let l) = link else { continue }
                        for (k, child) in ITermAPI.fields(l) {
                            guard case .bytes(let c) = child else { continue }
                            if k == 1 { summary(c) } else if k == 2 { tree(c) }
                        }
                    }
                }
                for (k, v) in ITermAPI.fields(t) {
                    guard case .bytes(let b) = v else { continue }
                    switch k {
                    case 3: tree(b)                                          // root split tree
                    case 6: summary(b)                                       // minimized sessions
                    case 12: if let s = ITermAPI.bytes(b, 1) { summary(s) }  // floating panes
                    default: break
                    }
                }
                win.tabs.append(Tab(id: string(ITermAPI.bytes(t, 2)), sessions: ids))
            }
            out.append(win)
        }
        return out
    }
}
