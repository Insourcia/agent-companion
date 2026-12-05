import AgtCore
@testable import AgtLifecycle
@testable import AgtLive
import Darwin
import Foundation
import GRDB
import Testing

/// Leftover processes: attribution and exclusions on made-up process tables (no process is read or signaled),
/// then a stop on a process the test starts itself.
@Suite struct LeftoversTests {
    static func p(_ pid: pid_t, _ ppid: pid_t, start: Int = 1000, _ comm: String) -> Processes.Info {
        Processes.Info(pid: pid, ppid: ppid, startSec: start, tty: nil, comm: comm)
    }

    static func plain(_ comm: String, _ args: [String] = []) -> Leftovers.Details {
        Leftovers.Details(path: "/opt/homebrew/bin/\(comm)", arguments: [comm] + args)
    }

    static func marked(_ comm: String, _ args: [String] = [], session: String? = nil, claude: pid_t? = nil,
                       path: String? = nil) -> Leftovers.Details {
        var d = Leftovers.Details(path: path ?? "/opt/homebrew/bin/\(comm)", arguments: [comm] + args)
        d.marked = true; d.sessionID = session; d.claudePID = claude
        return d
    }

    /// Detection on a made-up table: `details` stands for what `Leftovers.read` would find.
    static func find(_ table: [Processes.Info], details: [pid_t: Leftovers.Details] = [:], liveClaude: [pid_t: Int] = [:],
                     liveSessions: Set<String> = [], remembered: [Leftovers.Key: Leftovers.Owner] = [:], own: Set<pid_t> = [],
                     words: [String] = Leftovers.defaultProtected) -> [Leftovers.Found] {
        let input = Leftovers.Input(table: table, liveClaude: liveClaude, liveSessions: liveSessions, remembered: remembered,
                                    ownPIDs: own, words: words)
        return Leftovers.find(input) { details[$0.pid] ?? plain($0.comm) }
    }

    static func owner(_ session: String, claude: pid_t, start: Int = 900) -> Leftovers.Owner {
        Leftovers.Owner(sessionID: session, claude: Leftovers.Key(pid: claude, start: start), cwd: "/work/app")
    }

    // MARK: Attribution

    @Test func rememberedTreeOfAClosedSessionIsItsLeftover() {
        let table = [Self.p(100, 1, "zsh"), Self.p(101, 100, "node"), Self.p(102, 101, "esbuild")]
        let remembered = [Leftovers.Key(pid: 100, start: 1000): Self.owner("S1", claude: 90),
                          Leftovers.Key(pid: 101, start: 1000): Self.owner("S1", claude: 90)]
        let details: [pid_t: Leftovers.Details] = [100: Leftovers.Details(path: "/bin/zsh", arguments: ["/bin/zsh", "-c", "npm run dev"])]
        let found = Self.find(table, details: details, remembered: remembered)
        #expect(found.count == 1)
        #expect(found.first?.root.pid == 100)
        #expect(found.first?.members.map(\.pid).sorted() == [101, 102])
        #expect(found.first?.sessionID == "S1")
        #expect(found.first?.source == .snapshot)
        #expect(found.first?.sessionCwd == "/work/app")
    }

    @Test func detachedWorkOfAnOpenSessionIsNotALeftover() {
        // Claude 90 still runs with the same start time: what it detached is its own work.
        let table = [Self.p(90, 50, start: 900, "claude"), Self.p(100, 1, "node")]
        let remembered = [Leftovers.Key(pid: 100, start: 1000): Self.owner("S1", claude: 90)]
        #expect(Self.find(table, liveClaude: [90: 900], remembered: remembered).isEmpty)
        // The same pid with another start time: the session is gone, the pid was reused.
        let reused = [Self.p(90, 50, start: 2000, "claude"), Self.p(100, 1, "node")]
        #expect(Self.find(reused, liveClaude: [90: 2000], remembered: remembered).map(\.root.pid) == [100])
    }

    @Test func nothingInsideALiveSessionTreeIsALeftover() {
        let table = [Self.p(90, 50, start: 900, "claude"), Self.p(100, 90, "node"), Self.p(101, 100, "node")]
        let details: [pid_t: Leftovers.Details] = [100: Self.marked("node", claude: 4242), 101: Self.marked("node", claude: 4242)]
        #expect(Self.find(table, details: details, liveClaude: [90: 900]).isEmpty)
    }

    @Test func environmentMarksWhatNoSnapshotSaw() {
        let table = [Self.p(200, 1, "node"), Self.p(201, 1, "python3"), Self.p(202, 1, "Finder")]
        let details: [pid_t: Leftovers.Details] = [
            200: Self.marked("node", ["server.js"], session: "S2", claude: 4242),
            201: Self.marked("python3", ["-m", "http.server"]),
        ]
        let found = Self.find(table, details: details)
        #expect(found.map(\.root.pid) == [200, 201])
        #expect(found[0].sessionID == "S2" && found[0].source == .environment)
        #expect(found[1].sessionID == nil)
    }

    @Test func liveClaudeNamedByTheEnvironmentKeepsItsWork() {
        let table = [Self.p(90, 50, start: 900, "claude"), Self.p(200, 1, start: 1000, "node"), Self.p(201, 1, start: 800, "node")]
        let details: [pid_t: Leftovers.Details] = [200: Self.marked("node", session: "S1", claude: 90),
                                                   // Started before claude 90: the pid it names was reused since.
                                                   201: Self.marked("node", session: "S0", claude: 90)]
        #expect(Self.find(table, details: details, liveClaude: [90: 900]).map(\.root.pid) == [201])
    }

    @Test func withoutClaudePIDTheSessionIdDecides() {
        let table = [Self.p(200, 1, "node"), Self.p(201, 1, "node")]
        let details: [pid_t: Leftovers.Details] = [200: Self.marked("node", session: "OPEN"), 201: Self.marked("node", session: "GONE")]
        let found = Self.find(table, details: details, liveSessions: ["OPEN"])
        #expect(found.map(\.root.pid) == [201])
    }

    @Test func outputFileNamesTheSessionOfAHiddenEnvironment() {
        let table = [Self.p(300, 1, "tail")]
        var d = Leftovers.Details(path: "/usr/bin/tail", arguments: ["tail", "-f", "log.txt"])
        d.outputSession = "cccccccc-1111-4111-8111-000000000001"
        let found = Self.find(table, details: [300: d])
        #expect(found.first?.source == .output)
        #expect(found.first?.sessionID == "cccccccc-1111-4111-8111-000000000001")
        #expect(Self.find(table, details: [300: d], liveSessions: ["cccccccc-1111-4111-8111-000000000001"]).isEmpty)
        let path = "/private/tmp/claude-501/-Users-alice-code-app/cccccccc-1111-4111-8111-000000000001/tasks/b1x2.output"
        #expect(Leftovers.outputSession(path) == "cccccccc-1111-4111-8111-000000000001")
        #expect(Leftovers.outputSession("/tmp/log.txt") == nil)
    }

    @Test func folderGivesTheSessionRunningWhenTheProcessStarted() {
        let sessions: [(id: String, startedAt: Int64?, lastMessageAt: Int64?)] = [
            ("old", 1_000_000, 2_000_000),     // ended before the process started
            ("cur", 3_000_000, 9_000_000),     // active when it started
            ("new", 6_000_000, 9_500_000),     // started after it
        ]
        #expect(Leftovers.attribute(processStart: 5_000_000, sessions: sessions) == "cur")
        // No session active then: the last one started before.
        #expect(Leftovers.attribute(processStart: 5_000_000, sessions: [sessions[0]]) == "old")
        #expect(Leftovers.attribute(processStart: 500_000, sessions: sessions) == nil)
        #expect(Leftovers.attribute(processStart: 5_000_000, sessions: []) == nil)
    }

    // MARK: Exclusions

    @Test func agentCompanionAndClaudeAreNeverLeftovers() {
        let table = [Self.p(400, 1, "agco"), Self.p(401, 1, "claude"), Self.p(402, 1, "2.1.337"), Self.p(403, 1, "node"),
                     Self.p(404, 1, "AgentCompanion"), Self.p(500, 1, "agcod"), Self.p(501, 500, "node")]
        let details: [pid_t: Leftovers.Details] = [
            400: Self.marked("agco", ["mcp-relay", "tavily", "--", "npx", "tavily-mcp"]),
            401: Self.marked("claude"),
            402: Self.marked("2.1.337", path: "/Users/alice/.local/share/claude/versions/2.1.337"),
            403: Self.marked("node", ["/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"]),
            404: Self.marked("AgentCompanion", path: "/Users/alice/Applications/Agent Companion.app/Contents/MacOS/AgentCompanion"),
            500: Self.marked("agcod"),
            501: Self.marked("node"),
        ]
        #expect(Self.find(table, details: details, own: [500]).isEmpty)
    }

    @Test func terminalShellsSystemProgramsAndAppsAreNeverLeftovers() {
        let table = [Self.p(600, 1, "zsh"), Self.p(601, 1, "login"), Self.p(602, 1, "mds_stores"), Self.p(603, 1, "iTerm2"),
                     Self.p(604, 1, "zsh"), Self.p(605, 1, "Google Chrome"), Self.p(606, 1, "Chromium")]
        let details: [pid_t: Leftovers.Details] = [
            600: Self.marked("zsh", path: "/bin/zsh").with(arguments: ["-zsh"]),
            601: Self.marked("login", path: "/usr/bin/login"),
            602: Self.marked("mds_stores", path: "/System/Library/Frameworks/CoreServices.framework/mds_stores"),
            603: Self.marked("iTerm2", path: "/Applications/iTerm.app/Contents/MacOS/iTerm2"),
            // A command shell is the session's work, an automation browser too.
            604: Self.marked("zsh", ["-c", "-l", "npm run dev"], path: "/bin/zsh"),
            605: Self.marked("Google Chrome", ["--remote-debugging-pipe", "--user-data-dir=/var/folders/x"],
                             path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
            606: Self.marked("Chromium", path: "/Users/alice/Library/Caches/ms-playwright/chromium-1140/chrome-mac/Chromium.app/Contents/MacOS/Chromium"),
        ]
        #expect(Self.find(table, details: details).map(\.root.pid) == [604, 605, 606])
    }

    @Test func protectedWordsSpareTheWholeTree() {
        let table = [Self.p(700, 1, "portly"), Self.p(701, 700, "node"), Self.p(710, 1, "node"), Self.p(711, 710, "tmux"),
                     Self.p(720, 1, "ollama")]
        let details: [pid_t: Leftovers.Details] = [
            700: Self.marked("portly", ["daemon"]),
            710: Self.marked("node", ["server.js"]),
            711: Self.marked("tmux", ["new", "-d"]),
            720: Self.marked("ollama", ["serve"]),
        ]
        #expect(Self.find(table, details: details).map(\.root.pid) == [720])
        // A word added by the user, whatever its case.
        #expect(Self.find(table, details: details, words: Leftovers.normalize(Leftovers.defaultProtected + ["  OLLAMA "])).isEmpty)
        #expect(Leftovers.defaultProtected.contains("portly") && Leftovers.defaultProtected.contains("tmux"))
    }

    @Test func interactiveShellRule() {
        #expect(Leftovers.isInteractiveShell(comm: "zsh", arguments: ["-zsh"]))
        #expect(Leftovers.isInteractiveShell(comm: "zsh", arguments: ["/bin/zsh", "-l"]))
        #expect(Leftovers.isInteractiveShell(comm: "bash", arguments: ["bash"]))
        #expect(!Leftovers.isInteractiveShell(comm: "zsh", arguments: ["/bin/zsh", "-c", "sleep 1"]))
        #expect(!Leftovers.isInteractiveShell(comm: "bash", arguments: ["bash", "-lc", "make watch"]))
        #expect(!Leftovers.isInteractiveShell(comm: "sh", arguments: ["sh", "./run.sh"]))
        #expect(!Leftovers.isInteractiveShell(comm: "fish", arguments: ["fish", "--command=make"]))
        #expect(!Leftovers.isInteractiveShell(comm: "node", arguments: ["node"]))
    }

    @Test func shortCommandUnwrapsClaudeCodeShell() {
        let wrapped = Leftovers.Details(path: "/bin/zsh", arguments: ["/bin/zsh", "-c", "-l",
            "source /Users/alice/.claude/shell-snapshots/snapshot-zsh-1.sh && eval 'npm run dev -- --port 5173' < /dev/null && pwd -P >| /tmp/x"])
        #expect(Leftovers.shortCommand(wrapped, comm: "zsh") == "npm run dev -- --port 5173")
        let node = Leftovers.Details(path: "/opt/homebrew/Cellar/node/22/bin/node", arguments: ["node", "server.js", "--watch"])
        #expect(Leftovers.shortCommand(node, comm: "node") == "node server.js --watch")
    }

    // MARK: Tracker

    static func session(_ id: String, pid: Int32, start: Int) -> LiveSession {
        let entry = try! JSONDecoder().decode(RegistryEntry.self, from: Data(#"{"pid":\#(pid),"sessionId":"\#(id)","cwd":"/work/app"}"#.utf8))
        return LiveSession(entry: entry, profileID: 1, configDir: "/tmp", startSec: start, tty: nil, memory: 0, childrenMemory: 0,
                           cpuMs: 0, children: [])
    }

    /// The shell Claude Code runs a command in, and plain programs for the rest.
    static func fakeRead(_ p: Processes.Info) -> Leftovers.Details {
        p.comm == "zsh" ? Leftovers.Details(path: "/bin/zsh", arguments: ["/bin/zsh", "-c", "npm run dev"]) : plain(p.comm)
    }

    @Test func trackerRemembersASessionTreeAndFindsItOnceTheSessionIsGone() {
        let t = LeftoverTracker()
        t.ownPIDs = []
        t.reader = Self.fakeRead
        t.pathOf = { _ in nil }
        let s = Self.session("S1", pid: 90, start: 900)
        // Open session: its tree is its own work.
        t.observe(table: [Self.p(90, 50, start: 900, "claude"), Self.p(100, 90, "zsh"), Self.p(101, 100, "node")], sessions: [s], now: 1_000)
        #expect(t.current().isEmpty)
        // Session closed: the shell, adopted by launchd, and the server it started are left behind.
        t.observe(table: [Self.p(100, 1, "zsh"), Self.p(101, 100, "node")], sessions: [], now: 2_000)
        let first = t.current()
        #expect(first.map(\.pid) == [100])
        #expect(first.first?.session_id == "S1" && first.first?.source == "snapshot")
        #expect(first.first?.members.map(\.pid) == [101])
        #expect(first.first?.since == 2_000)
        // The next scan keeps the time it was first found; a protected word added later takes it off the list.
        t.observe(table: [Self.p(100, 1, "zsh"), Self.p(101, 100, "node")], sessions: [], now: 3_000)
        #expect(t.current().first?.since == 2_000)
        t.setProtected(["NODE"])
        t.observe(table: [Self.p(100, 1, "zsh"), Self.p(101, 100, "node")], sessions: [], now: 4_000)
        #expect(t.current().isEmpty)
    }

    @Test func trackerDoesNotRememberTheTreeOfANestedSessionAsItsParents() {
        let t = LeftoverTracker()
        t.ownPIDs = []
        t.reader = Self.fakeRead
        t.pathOf = { _ in nil }
        let outer = Self.session("OUTER", pid: 90, start: 900), inner = Self.session("INNER", pid: 95, start: 950)
        t.observe(table: [Self.p(90, 50, start: 900, "claude"), Self.p(95, 90, start: 950, "claude"), Self.p(100, 95, "node")],
                  sessions: [outer, inner], now: 1_000)
        t.observe(table: [Self.p(90, 50, start: 900, "claude"), Self.p(100, 1, "node")], sessions: [outer], now: 2_000)
        #expect(t.current().map(\.session_id) == ["INNER"])
    }

    // MARK: Stopping a process of the test's own

    /// `/bin/sleep 300`, started by the test: the only process the stop tests signal.
    static func spawnSleep() throws -> (Process, Leftovers.Key) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["300"]
        try proc.run()
        var info: Processes.Info?
        for _ in 0..<50 where info == nil {
            info = Processes.info(pid: proc.processIdentifier)
            if info == nil { usleep(20_000) }
        }
        let start = try #require(info?.startSec)
        return (proc, Leftovers.Key(pid: proc.processIdentifier, start: start))
    }

    static func cleanUp(_ proc: Process) {
        if proc.isRunning { proc.terminate(); proc.waitUntilExit() }
    }

    @Test func stopChecksTheStartTimeBeforeSignaling() throws {
        let (proc, key) = try Self.spawnSleep()
        defer { Self.cleanUp(proc) }
        // Listed with another start time: a reused pid in real life. Nothing is signaled.
        let stale = Leftovers.terminate([Leftovers.Key(pid: key.pid, start: key.start - 3600)], grace: 0.3)
        #expect(stale.signaled.isEmpty && stale.ended.isEmpty)
        #expect(Leftovers.running(key))
        #expect(proc.isRunning)
        // The right identity: SIGTERM is enough for sleep.
        let r = Leftovers.terminate([key], grace: 2)
        #expect(r.signaled == [key] && r.ended == [key])
        proc.waitUntilExit()
        #expect(proc.terminationReason == .uncaughtSignal && proc.terminationStatus == SIGTERM)
        #expect(!Leftovers.running(key))
    }

    @Test func cleanerStopsJournalsAndReportsTheMemoryFreed() throws {
        let sb = try LSandbox()
        let cleaner = LeftoverCleaner(lifecycle: sb.lifecycle)
        cleaner.grace = 2
        let (proc, key) = try Self.spawnSleep()
        defer { Self.cleanUp(proc) }
        func leftover(start: Int) -> Leftover {
            Leftover(pid: key.pid, start_sec: start, name: "sleep", command: "sleep 300", session_id: "cccccccc-1111-4111-8111-000000000001",
                     source: "snapshot", since: nowMs() - 60_000, members: [], cwd: nil)
        }
        // A stale identity is refused at the last check: nothing ends, nothing is journaled.
        cleaner.scanOverride = { [leftover(start: key.start + 7)] }
        let none = try cleaner.stop(.all, reason: .manual)
        #expect(none.stopped.first?.processes == 0 && none.freed_bytes == 0)
        #expect(proc.isRunning)
        #expect(try sb.count("SELECT count(*) FROM leftover_kills") == 0)

        cleaner.scanOverride = { [leftover(start: key.start)] }
        #expect(throws: AgtError.self) { try cleaner.stop(.pid(key.pid &+ 1), reason: .manual) }
        let r = try cleaner.stop(.pid(key.pid), reason: .manual)
        proc.waitUntilExit()
        #expect(!proc.isRunning)
        #expect(r.stopped.count == 1 && r.stopped[0].processes == 1 && r.stopped[0].still_running == 0)
        #expect(r.freed_bytes > 0 && r.freed_bytes == r.stopped[0].freed_bytes)
        let row = try #require(try sb.pool.read { try Row.fetchOne($0, sql: "SELECT * FROM leftover_kills") })
        #expect(row["pid"] as Int32 == key.pid && row["proc_start"] as Int == key.start)
        #expect(row["name"] as String == "sleep" && row["reason"] as String == "manual")
        #expect(row["freed_bytes"] as Int64 == r.freed_bytes && (row["rss_bytes"] as Int64) > 0)
        #expect(row["session_id"] as String? == "cccccccc-1111-4111-8111-000000000001")
        let history = cleaner.history()
        #expect(history.count == 1 && history[0].reason == "manual" && history[0].freed_bytes == r.freed_bytes)
    }

    @Test func settingsDefaultsAndChanges() throws {
        let sb = try LSandbox()
        let cleaner = LeftoverCleaner(lifecycle: sb.lifecycle)
        var s = cleaner.settings()
        #expect(!s.auto_clean && s.delay_minutes == 10 && s.protected == Leftovers.defaultProtected)
        s = try cleaner.update(autoClean: true, delayMinutes: 5, protect: [" Ollama "], unprotect: ["ssh-agent"])
        #expect(s.auto_clean && s.delay_minutes == 5 && s.protected.contains("ollama") && !s.protected.contains("ssh-agent"))
        #expect(cleaner.settings() == s)
        #expect(sb.lifecycle.live.leftovers.protectedWords() == s.protected)
        #expect(throws: AgtError.self) { try cleaner.update(delayMinutes: 0) }
        #expect(throws: AgtError.self) { try cleaner.update(unprotect: ["not-there"]) }
        #expect(throws: AgtError.self) { try cleaner.update(protect: ["  "]) }
    }
}

extension Leftovers.Details {
    func with(arguments: [String]) -> Leftovers.Details { var d = self; d.arguments = arguments; return d }
}
