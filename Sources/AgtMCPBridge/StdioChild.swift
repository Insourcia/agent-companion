import AgtCore
import Foundation

/// Process of a stdio MCP server: one JSON line per message on stdin and stdout. Launched in its own process
/// group, so that stopping it also takes down whatever `npx` or `uvx` spawn under it. stderr goes to
/// /dev/null: a server may write its tokens there, nothing of it is kept.
final class StdioChild: @unchecked Sendable {
    let pid: pid_t
    /// Fingerprint of the expanded declaration this process was launched with.
    var fingerprint = ""
    private let stdinFD: Int32
    private let stdoutFD: Int32
    private let writeQueue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var lines = LineBuffer()
    private let lock = NSLock()
    private var exited = false
    /// Only touched on `writeQueue`.
    private var stdinOpen = true

    private init(pid: pid_t, stdinFD: Int32, stdoutFD: Int32, label: String) {
        self.pid = pid; self.stdinFD = stdinFD; self.stdoutFD = stdoutFD
        writeQueue = DispatchQueue(label: "agcod.mcp.\(label).stdin")
    }

    /// `onLine` and `onExit` are called on `queue`. `onExit` receives the raw `waitpid` status.
    static func launch(spec: MCPServerSpec, path: String, queue: DispatchQueue,
                       onLine: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) throws -> StdioChild {
        var inPipe: [Int32] = [0, 0], outPipe: [Int32] = [0, 0]
        guard pipe(&inPipe) == 0 else { throw MCPBridgeFailure(L(format: "pipe: %@", String(cString: strerror(errno)))) }
        guard pipe(&outPipe) == 0 else {
            close(inPipe[0]); close(inPipe[1])
            throw MCPBridgeFailure(L(format: "pipe: %@", String(cString: strerror(errno))))
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        if let cwd = spec.cwd { posix_spawn_file_actions_addchdir_np(&actions, cwd) }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Its own process group, and no daemon descriptor inherited apart from 0, 1 and 2.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attr, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigdefault(&attr, &defaults)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        // `${VAR}` and `${VAR:-default}` expanded as Claude Code does; a variable that cannot be found prevents the
        // launch rather than passing the literal `${VAR}` to the server (seen on 23/11 with the tavily key).
        let decl = spec.resolved(base: env)
        let command = decl.command, args = decl.args
        for (k, v) in decl.env { env[k] = v }
        if !decl.missing.isEmpty {
            throw MCPBridgeFailure(L(format: "“%@”: variable not found %@ (neither in the daemon's environment nor through launchctl getenv)", spec.name, decl.missing.sorted().joined(separator: ", ")))
        }
        // `env` looks the command up in the given PATH, as Claude Code would from the shell.
        let argv = ["/usr/bin/env", command] + args
        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cArgv.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let r = posix_spawn(&pid, "/usr/bin/env", &actions, &attr, cArgv, cEnv)
        close(inPipe[0]); close(outPipe[1])
        guard r == 0 else {
            close(inPipe[1]); close(outPipe[0])
            throw MCPBridgeFailure(L(format: "launching “%@”: %@", spec.name, String(cString: strerror(r))))
        }
        _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(inPipe[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[0], F_SETFL, fcntl(outPipe[0], F_GETFL) | O_NONBLOCK)

        let child = StdioChild(pid: pid, stdinFD: inPipe[1], stdoutFD: outPipe[0], label: spec.name)
        child.fingerprint = MCPServerSpec.fingerprint(command: command, args: args, env: decl.env)
        let src = DispatchSource.makeReadSource(fileDescriptor: outPipe[0], queue: queue)
        src.setEventHandler { [weak child] in child?.readAvailable(onLine) }
        src.setCancelHandler { close(outPipe[0]) }
        child.readSource = src
        src.resume()
        // One thread per child waits for it to exit: blocking waitpid, with no race against a child that dies at once.
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            queue.async {
                child.markExited()
                onExit(status)
            }
        }
        return child
    }

    private func readAvailable(_ onLine: (Data) -> Void) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(stdoutFD, &buf, buf.count)
            if n > 0 {
                for l in lines.append(Data(buf[0..<n])) { onLine(l) }
                continue
            }
            if n == 0 { readSource?.cancel(); readSource = nil }
            return
        }
    }

    private func markExited() {
        lock.lock(); exited = true; lock.unlock()
        readSource?.cancel(); readSource = nil
        writeQueue.async { self.closeStdin() }
    }

    private func closeStdin() {
        if stdinOpen { close(stdinFD); stdinOpen = false }
    }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return !exited }

    /// Sends a message (one line). Writing happens off the bridge's queue: a server that stops reading
    /// only blocks its own write queue.
    func send(_ data: Data) {
        var line = data
        line.append(0x0A)
        writeQueue.async {
            guard self.stdinOpen else { return }
            _ = UnixSocket.writeAll(self.stdinFD, line)
        }
    }

    /// Closes stdin (a stdio server stops on its own), then SIGTERM to the group, then SIGKILL after 3 s to
    /// whatever is left of the group (the `node` launched by `npx` sometimes outlives its parent).
    func stop() {
        let pid = self.pid
        writeQueue.async {
            self.closeStdin()
            kill(-pid, SIGTERM)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if kill(-pid, 0) == 0 { kill(-pid, SIGKILL) }
        }
    }
}
