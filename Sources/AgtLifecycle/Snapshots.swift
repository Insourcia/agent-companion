import AgtCore
import AgtLive
import Darwin
import Foundation
import GRDB

/// Capture of the iTerm layout (every 60 s, ported from `cc-tabs-snapshot`) and restore after
/// a reboot (ported from `ccrestore`). Snapshots have the shape of `layout.json`.
public final class Snapshots: @unchecked Sendable {
    public let lifecycle: Lifecycle
    let queue = DispatchQueue(label: "agcod.snapshots", qos: .utility)
    var timer: DispatchSourceTimer?
    public static let keepDays = 7
    /// `kern.boottime` drifts by about a second: two instants less than 60 s apart are the same boot.
    public static let bootDrift = 60

    public init(lifecycle: Lifecycle) { self.lifecycle = lifecycle }

    /// Called after each capture, even with no change (Notion mirror of the layout).
    public var onCaptured: ((Layout) -> Void)?

    // MARK: Shape of layout.json

    public struct Layout: Codable, Sendable {
        public var boot_epoch: Int
        public var captured_at: Int
        public var panes: [Pane]
    }

    public struct Pane: Codable, Sendable {
        public var window_id: Int
        public var window_order: Int
        public var bounds: [Int]?
        public var tab: Int
        public var pane: Int
        public var tty: String?
        public var iterm_session: String?
        public var title: String?
        public var window_slot: Int?
        public var claude: Claude?
    }

    public struct Claude: Codable, Sendable {
        public var session_id: String
        public var profile: String?
        public var cwd: String?
        public var name: String?
        public var status: String?
        public var pid: Int?
        public var config_dir: String?
    }

    public static func bootEpoch() -> Int {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &tv, &size, nil, 0)
        return Int(tv.tv_sec)
    }

    static let spinner = try! NSRegularExpression(pattern: "^[\\u2190-\\u2bff\\u2800-\\u28ff\\u00b7*]+\\s*")

    static func cleanTitle(_ s: String) -> String {
        spinner.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }

    /// Script for a full read (windows, positions, tabs, panes). `tab` is an AppleScript reserved
    /// word: the separator goes through a variable.
    /// Bulk read, like `Scripts.listSessions`: property by property and tab by tab, the capture
    /// took up to 15 s with about sixty tabs and held up iTerm's AppleScript queue (wake blocked).
    public static let layoutScript = """
    set sep to ASCII character 9
    tell application "iTerm2"
      set out to ""
      repeat with wIndex from 1 to count of windows
        set w to window wIndex
        try
          set wid to id of w
          try
            set b to bounds of w
            set boundsText to (item 1 of b as text) & "," & (item 2 of b as text) & "," & (item 3 of b as text) & "," & (item 4 of b as text)
          on error
            set boundsText to ""
          end try
          set ttys to tty of every session of every tab of w
          set uids to unique id of every session of every tab of w
          set nms to name of every session of every tab of w
          repeat with tIndex from 1 to count of ttys
            set tt to item tIndex of ttys
            set tu to item tIndex of uids
            set tn to item tIndex of nms
            repeat with sIndex from 1 to count of tt
              set out to out & wid & sep & wIndex & sep & boundsText & sep & tIndex & sep & sIndex & sep & (item sIndex of tt) & sep & (item sIndex of tu) & sep & (item sIndex of tn) & linefeed
            end repeat
          end repeat
        end try
      end repeat
      return out
    end tell
    """

    /// Builds the snapshot from the script output and the live sessions (joined by tty).
    public static func layout(from out: String, live: [LiveSession], boot: Int, now: Int) -> Layout {
        let byTTY = Dictionary(live.compactMap { l in l.shownTTY.map { ($0, l) } }, uniquingKeysWith: { a, b in
            (a.entry.updatedAt ?? 0) >= (b.entry.updatedAt ?? 0) ? a : b
        })
        var panes: [Pane] = []
        for line in out.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 8, let wid = Int(f[0]), let wi = Int(f[1]), let ti = Int(f[3]), let si = Int(f[4]) else { continue }
            let bounds = f[2].split(separator: ",").compactMap { Int($0) }
            let tty = f[5].isEmpty ? nil : f[5]
            var claude: Claude?
            if let tty, let l = byTTY[tty] {
                claude = Claude(session_id: l.entry.sessionId,
                                profile: (l.configDir as NSString).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                                cwd: l.entry.cwd, name: l.entry.name, status: l.entry.status, pid: Int(l.entry.pid), config_dir: l.configDir)
            }
            panes.append(Pane(window_id: wid, window_order: wi, bounds: bounds.count == 4 ? bounds : nil, tab: ti, pane: si,
                              tty: tty, iterm_session: f[6], title: cleanTitle(f[7...].joined(separator: "\t")),
                              window_slot: nil, claude: claude))
        }
        // Window rank by on-screen position: the AppleScript order follows the front-to-back order, which changes on every click.
        let windows = Dictionary(panes.map { ($0.window_id, $0.bounds ?? [0, 0, 0, 0]) }, uniquingKeysWith: { a, _ in a })
        let order = windows.keys.sorted { a, b in
            let x = windows[a]!, y = windows[b]!
            return (x[0], x[1], a) < (y[0], y[1], b)
        }
        let slot = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0 + 1) })
        for i in panes.indices { panes[i].window_slot = slot[panes[i].window_id] }
        return Layout(boot_epoch: boot, captured_at: now, panes: panes)
    }

    // MARK: Capture

    public func start(interval: TimeInterval = 60) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: interval, leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if self.lifecycle.iterm.permission(ask: false) == .granted { _ = try? self.capture() } else { self.importLegacyLayouts() }
        }
        t.resume()
        timer = t
    }

    /// One capture; writes nothing if the layout has not changed. iTerm closed: nothing is written.
    @discardableResult
    public func capture() throws -> Int64? {
        guard lifecycle.iterm.isRunning else { return nil }
        let out = try lifecycle.iterm.runAllowed(Self.layoutScript, ask: false)
        let layout = Self.layout(from: out, live: lifecycle.live.snapshot(), boot: Self.bootEpoch(), now: Int(Date().timeIntervalSince1970))
        onCaptured?(layout)
        return try store(layout)
    }

    /// Records a snapshot if it differs from the previous one of the same boot, and purges beyond 7 days.
    @discardableResult
    public func store(_ layout: Layout) throws -> Int64? {
        let enc = JSONEncoder.sorted
        let json = String(decoding: try enc.encode(layout), as: UTF8.self)
        var key = layout; key.captured_at = 0
        let keyJSON = String(decoding: try enc.encode(key), as: UTF8.self)
        return try lifecycle.db.write { db -> Int64? in
            let cutoff = Int(Date().timeIntervalSince1970) - Self.keepDays * 86400
            try db.execute(sql: "DELETE FROM iterm_snapshots WHERE captured_at < ?", arguments: [cutoff])
            if let prev = try Row.fetchOne(db, sql: "SELECT boot_epoch, layout FROM iterm_snapshots ORDER BY captured_at DESC LIMIT 1"),
               abs((prev["boot_epoch"] as Int? ?? 0) - layout.boot_epoch) <= Self.bootDrift,
               let pl = (prev["layout"] as String?)?.data(using: .utf8), var p = try? JSONDecoder().decode(Layout.self, from: pl) {
                p.captured_at = 0
                p.boot_epoch = layout.boot_epoch
                if String(decoding: try enc.encode(p), as: UTF8.self) == keyJSON { return nil }
            }
            try db.execute(sql: "INSERT INTO iterm_snapshots(boot_epoch, captured_at, layout) VALUES(?,?,?)",
                           arguments: [layout.boot_epoch, layout.captured_at, json])
            return db.lastInsertedRowID
        }
    }

    /// Takes over the `cc-tabs-snapshot` snapshots (layout.json, boots/, history/) of the last 7 days,
    /// as long as the daemon is not allowed to read iTerm itself.
    public func importLegacyLayouts() {
        let base = lifecycle.legacy.dir
        var files = [base.appendingPathComponent("layout.json")]
        for sub in ["boots", "history"] {
            let d = base.appendingPathComponent(sub)
            files += ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).filter { $0.hasSuffix(".json") }
                .map { d.appendingPathComponent($0) }
        }
        let cutoff = Int(Date().timeIntervalSince1970) - Self.keepDays * 86400
        var n = 0
        for f in files {
            guard let d = FileManager.default.contents(atPath: f.path),
                  let l = try? JSONDecoder().decode(Layout.self, from: d), l.captured_at >= cutoff else { continue }
            let exists = (try? lifecycle.db.read { db in
                try Bool.fetchOne(db, sql: "SELECT 1 FROM iterm_snapshots WHERE captured_at=? AND abs(boot_epoch-?) <= ?",
                                  arguments: [l.captured_at, l.boot_epoch, Self.bootDrift])
            }) ?? nil
            if exists == true { continue }
            // Same deduplication as a capture: a layout identical to the previous one is not kept.
            if (try? store(l)) ?? nil != nil { n += 1 }
        }
        if n > 0 { AgtLog.shared.info("instantanés iTerm : \(n) repris de cc-tabs") }
    }

    // MARK: Restauration

    public struct RestoreOptions: Sendable {
        public var typeOnly = false
        public var dryRun = false
        public var all = false
        public var snapshotID: Int64?
        public var current = false
        public var stagger = 3
        public var asleepOverHours = 24.0
        public var keepRecent = 10
        public var localOK = false
        /// Restricts the restore to these sessions (boxes unchecked in the app's banner).
        public var only: Set<String>?
        public init() {}
    }

    public struct RestorePlan: Codable, Sendable {
        public var snapshot_id: Int64
        public var boot_epoch: Int
        public var captured_at: Int
        public var windows: [[String]]          // session ids per window
        public var opened: [String]
        public var left_asleep: [String]
        public var already_live: [String]
        public var scripts: [String]?
        public var handoffs: [String]?
    }

    /// Snapshot to restore: the most recent one taken before the current boot that contains a Claude session.
    func pick(_ o: RestoreOptions) throws -> (Int64, Layout) {
        let boot = Self.bootEpoch()
        let rows = try lifecycle.db.read { db in
            try Row.fetchAll(db, sql: "SELECT id, boot_epoch, layout FROM iterm_snapshots ORDER BY captured_at DESC")
        }
        for r in rows {
            let id: Int64 = r["id"]
            if let want = o.snapshotID, want != id { continue }
            let b: Int = r["boot_epoch"] ?? 0
            if o.snapshotID == nil && !o.current && abs(b - boot) <= Self.bootDrift { continue }
            guard let d = (r["layout"] as String?)?.data(using: .utf8), let l = try? JSONDecoder().decode(Layout.self, from: d),
                  l.panes.contains(where: { $0.claude != nil }) else { continue }
            return (id, l)
        }
        throw AgtError.notFound(o.snapshotID != nil ? L(format: "snapshot %@ not found", "\(o.snapshotID!)") : L("no snapshot taken before the current restart"))
    }

    public func restore(_ o: RestoreOptions) throws -> RestorePlan {
        let (sid, layout) = try pick(o)
        if !o.dryRun, let polluted = Self.itermPolluted() {
            throw AgtError.refused(L(format: "iTerm2 (pid %@) inherited CLAUDE_CODE_CHILD_SESSION: its sessions would think they are subagents. Quit iTerm and relaunch it from the Dock.", "\(polluted)"))
        }
        let liveIDs = Set(lifecycle.live.refreshNow().map(\.entry.sessionId))
        // Archived since the snapshot: done with, unless asked for by name.
        let archived = try lifecycle.db.read { Set(try String.fetchAll($0, sql: "SELECT id FROM sessions WHERE archived_at IS NOT NULL")) }
        var seen = Set<String>()
        var panes: [Pane] = []
        var alreadyLive: [String] = []
        for p in layout.panes.sorted(by: { ($0.window_slot ?? $0.window_order, $0.tab, $0.pane) < ($1.window_slot ?? $1.window_order, $1.tab, $1.pane) }) {
            guard let c = p.claude, seen.insert(c.session_id).inserted else { continue }
            if liveIDs.contains(c.session_id) { alreadyLive.append(c.session_id); continue }
            if let only = o.only { if !only.contains(c.session_id) { continue } } else if archived.contains(c.session_id) { continue }
            panes.append(p)
        }
        // Sessions idle for a long time: left asleep (except the most recent, pinned and busy ones).
        var asleep: [String] = []
        if !o.all {
            let ids = panes.compactMap { $0.claude?.session_id }
            let meta = try lifecycle.db.read { db -> [String: (Int64?, Bool)] in
                var m: [String: (Int64?, Bool)] = [:]
                for id in ids {
                    if let r = try Row.fetchOne(db, sql: "SELECT last_message_at, pinned FROM sessions WHERE id=?", arguments: [id]) {
                        m[id] = (r["last_message_at"], (r["pinned"] as Int64? ?? 0) != 0)
                    }
                }
                return m
            }
            let recent = Set(ids.sorted { (meta[$0]?.0 ?? 0) > (meta[$1]?.0 ?? 0) }.prefix(o.keepRecent))
            let threshold = Int64(o.asleepOverHours * 3600_000)
            let now = nowMs()
            for p in panes {
                guard let c = p.claude, let m = meta[c.session_id], let last = m.0 else { continue }
                if c.status == "busy" || m.1 || recent.contains(c.session_id) || now - last <= threshold { continue }
                asleep.append(c.session_id)
            }
        }
        let open = panes.filter { !asleep.contains($0.claude!.session_id) }
        var groups: [[Pane]] = []
        for p in open {
            if let last = groups.last?.last, (last.window_slot ?? last.window_order) == (p.window_slot ?? p.window_order) {
                groups[groups.count - 1].append(p)
            } else {
                groups.append([p])
            }
        }
        var scripts: [String] = []
        var timeouts: [TimeInterval] = []
        for g in groups {
            let items = try g.map { p -> (Int, Bool, String) in
                let c = p.claude!
                let cmd: String
                if let t = try? lifecycle.target(c.session_id) {
                    let dir = c.config_dir ?? (c.profile.map { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("." + $0).path } ?? t.configDir)
                    var own = (try? lifecycle.target(c.session_id, configDir: dir)) ?? t
                    own.configDir = dir
                    // A dry run shows the commands without copying anything.
                    let r = lifecycle.conform(own, accountChosen: o.dryRun)
                    cmd = Lifecycle.resume(Queries.resumeCommand(sessionID: c.session_id, configDir: r.configDir, cwd: c.cwd ?? t.cwd), model: r.model, effort: r.effort)
                } else if let dir = c.config_dir {
                    cmd = Queries.resumeCommand(sessionID: c.session_id, configDir: dir, cwd: c.cwd)
                } else {
                    throw AgtError.notFound(L(format: "unknown session %@", c.session_id))
                }
                return (p.tab, !o.typeOnly, cmd)
            }
            scripts.append(Scripts.restoreWindow(bounds: g.first?.bounds, stagger: o.stagger, items: items))
            // The script waits `stagger` seconds between two tabs: the default 15 s timeout cut off any
            // window with more than five tabs. Plus a wide margin for an iTerm starting up after a reboot.
            timeouts.append(30 + Double(items.count * (o.stagger + 3)))
        }
        var plan = RestorePlan(snapshot_id: sid, boot_epoch: layout.boot_epoch, captured_at: layout.captured_at,
                               windows: groups.map { $0.map { $0.claude!.session_id } }, opened: open.map { $0.claude!.session_id },
                               left_asleep: asleep, already_live: alreadyLive, scripts: o.dryRun ? scripts : nil, handoffs: nil)
        if o.dryRun { return plan }
        // Sleeping ones first, then one window per call.
        if !asleep.isEmpty {
            let now = nowMs()
            try lifecycle.db.write { db in
                for p in panes where asleep.contains(p.claude!.session_id) {
                    let c = p.claude!
                    let dir = c.config_dir ?? c.profile.map { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("." + $0).path }
                    let profileID = try dir.flatMap { try Int64.fetchOne(db, sql: "SELECT id FROM profiles WHERE config_dir=?", arguments: [$0]) }
                    try db.execute(sql: """
                        INSERT INTO sleep_states(session_id, slept_at, resume_command, cwd, profile_id, note, reason, freed_bytes, tty, name)
                        VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(session_id) DO NOTHING
                        """, arguments: [c.session_id, now, dir.map { Queries.resumeCommand(sessionID: c.session_id, configDir: $0, cwd: c.cwd) },
                                         c.cwd, profileID, L("left asleep after the restart"), "auto", nil, nil, c.name])
                }
            }
            lifecycle.onChange(["sleep_states"])
        }
        var handoffs: [String] = []
        for (s, t) in zip(scripts, timeouts) {
            let out = try lifecycle.perform(s, ask: false, localOK: o.localOK, timeout: t)
            if let h = out.handoff { handoffs.append(h) }
        }
        plan.handoffs = handoffs.isEmpty ? nil : handoffs
        return plan
    }

    /// PID of iTerm if it inherited the environment of a Claude Code session.
    static func itermPolluted() -> pid_t? {
        for p in Processes.all() where p.comm == "iTerm2" {
            if Processes.environment(p.pid)["CLAUDE_CODE_CHILD_SESSION"] != nil { return p.pid }
        }
        return nil
    }
}

extension Scripts {
    /// Recreates a window: one tab per tab number, one vertical split per extra pane,
    /// then runs (or types without Enter) each command; the window position is applied at the end.
    public static func restoreWindow(bounds: [Int]?, stagger: Int, items: [(tab: Int, run: Bool, command: String)]) -> String {
        let list = items.map { "{\($0.tab), \($0.run ? "true" : "false"), \(q($0.command))}" }.joined(separator: ", ")
        let b = bounds.flatMap { $0.count == 4 ? "{\($0[0]), \($0[1]), \($0[2]), \($0[3])}" : nil }
        return """
        set panes to {\(list)}
        tell application "iTerm2"
          set w to missing value
          set curTab to 0
          set curSess to missing value
          repeat with p in panes
            set tIdx to item 1 of p
            set doRun to item 2 of p
            set cmd to item 3 of p
            if w is missing value then
              set w to (create window with default profile)
              set curTab to tIdx
              set curSess to current session of current tab of w
            else if tIdx is not curTab then
              tell w to set newTab to (create tab with default profile)
              set curTab to tIdx
              set curSess to current session of newTab
            else
              tell curSess to set newSess to (split vertically with default profile)
              set curSess to newSess
            end if
            tell curSess to write text cmd newline doRun
            if doRun and \(stagger) > 0 then delay \(stagger)
          end repeat
          \(b.map { "if w is not missing value then set bounds of w to \($0)" } ?? "")
          if w is not missing value then return (id of w) as text
          return ""
        end tell
        """
    }
}
