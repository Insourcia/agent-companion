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
                    c.setReadTimeout(0)
                    connected(c)
                    AgtLog.shared.info("iTerm : fermetures d'onglets suivies en direct")
                    lastError = ""
                    delay = 5
                    while true {
                        let msg = try c.next()
                        if let sessions = Self.layout(msg) { onLayout?(sessions) }
                        else if let (id, status) = Self.activateResponse(msg) { answered(id, status: status) }
                    }
                } catch {
                    connected(nil)
                    // Once per distinct failure: iTerm quitting or its API turned off would otherwise fill the log.
                    let e = "\(error)"
                    if e != lastError { AgtLog.shared.warn("iTerm : événements de session indisponibles : \(e)"); lastError = e }
                }
            }
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 2, 300)
        }
    }

    static let layoutChange: UInt64 = 8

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

    /// Session ids of `ServerOriginatedMessage.notification (1000) .layout_changed_notification (8)
    /// .list_sessions_response (1)`; nil for any other message. Buried sessions are left out: like a closed tab,
    /// they have no tab to go to (the AppleScript tab read does not list them either).
    static func layout(_ msg: [UInt8]) -> Set<String>? {
        guard let n = ITermAPI.bytes(msg, 1000), let change = ITermAPI.bytes(n, 8) else { return nil }
        var ids = Set<String>()
        guard let list = ITermAPI.bytes(change, 1) else { return ids }
        func summary(_ s: [UInt8]) { if let id = ITermAPI.bytes(s, 1) { ids.insert(String(decoding: id, as: UTF8.self)) } }
        func tree(_ node: [UInt8]) {
            for (num, link) in ITermAPI.fields(node) where num == 2 {
                guard case .bytes(let l) = link else { continue }
                for (k, child) in ITermAPI.fields(l) {
                    guard case .bytes(let c) = child else { continue }
                    if k == 1 { summary(c) } else if k == 2 { tree(c) }
                }
            }
        }
        for (wNum, window) in ITermAPI.fields(list) where wNum == 1 {
            guard case .bytes(let w) = window else { continue }
            for (tNum, tab) in ITermAPI.fields(w) where tNum == 1 {
                guard case .bytes(let t) = tab else { continue }
                for (k, v) in ITermAPI.fields(t) {
                    guard case .bytes(let b) = v else { continue }
                    switch k {
                    case 3: tree(b)                                          // root split tree
                    case 6: summary(b)                                       // minimized sessions
                    case 12: if let s = ITermAPI.bytes(b, 1) { summary(s) }  // floating panes
                    default: break
                    }
                }
            }
        }
        return ids
    }
}
