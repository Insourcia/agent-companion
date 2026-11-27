import AgtCore
import Foundation

/// Processus d'un serveur MCP stdio : une ligne JSON par message sur stdin et stdout. Lancé dans son propre
/// groupe de processus, pour que l'arrêt emporte aussi ce que `npx` ou `uvx` lancent sous lui. stderr part
/// vers /dev/null : un serveur peut y écrire ses jetons, rien n'en est gardé.
final class StdioChild: @unchecked Sendable {
    let pid: pid_t
    /// Empreinte de la déclaration développée avec laquelle ce processus a été lancé.
    var fingerprint = ""
    private let stdinFD: Int32
    private let stdoutFD: Int32
    private let writeQueue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var lines = LineBuffer()
    private let lock = NSLock()
    private var exited = false
    /// Touché seulement sur `writeQueue`.
    private var stdinOpen = true

    private init(pid: pid_t, stdinFD: Int32, stdoutFD: Int32, label: String) {
        self.pid = pid; self.stdinFD = stdinFD; self.stdoutFD = stdoutFD
        writeQueue = DispatchQueue(label: "agcod.mcp.\(label).stdin")
    }

    /// `onLine` et `onExit` sont appelés sur `queue`. `onExit` reçoit le statut brut de `waitpid`.
    static func launch(spec: MCPServerSpec, path: String, queue: DispatchQueue,
                       onLine: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) throws -> StdioChild {
        var inPipe: [Int32] = [0, 0], outPipe: [Int32] = [0, 0]
        guard pipe(&inPipe) == 0 else { throw MCPBridgeFailure("pipe : \(String(cString: strerror(errno)))") }
        guard pipe(&outPipe) == 0 else {
            close(inPipe[0]); close(inPipe[1])
            throw MCPBridgeFailure("pipe : \(String(cString: strerror(errno)))")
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
        // Groupe de processus à lui, et aucun descripteur du démon hérité en dehors de 0, 1 et 2.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attr, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigdefault(&attr, &defaults)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        // `${VAR}` et `${VAR:-défaut}` développés comme le fait Claude Code ; une variable introuvable empêche le
        // lancement plutôt que de passer le texte `${VAR}` au serveur (constaté le 23/11 avec la clé de tavily).
        let decl = spec.resolved(base: env)
        let command = decl.command, args = decl.args
        for (k, v) in decl.env { env[k] = v }
        if !decl.missing.isEmpty {
            throw MCPBridgeFailure("« \(spec.name) » : variable introuvable \(decl.missing.sorted().joined(separator: ", ")) (ni dans l'environnement du démon, ni par launchctl getenv)")
        }
        // `env` cherche la commande dans le PATH donné, comme le ferait Claude Code depuis le shell.
        let argv = ["/usr/bin/env", command] + args
        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cArgv.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let r = posix_spawn(&pid, "/usr/bin/env", &actions, &attr, cArgv, cEnv)
        close(inPipe[0]); close(outPipe[1])
        guard r == 0 else {
            close(inPipe[1]); close(outPipe[0])
            throw MCPBridgeFailure("lancement de « \(spec.name) » : \(String(cString: strerror(r)))")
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
        // Un fil par enfant attend sa fin : waitpid bloquant, sans course avec un enfant qui meurt tout de suite.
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

    /// Envoie un message (une ligne). L'écriture se fait hors de la file du pont : un serveur qui ne lit plus
    /// ne bloque que sa propre file d'écriture.
    func send(_ data: Data) {
        var line = data
        line.append(0x0A)
        writeQueue.async {
            guard self.stdinOpen else { return }
            _ = UnixSocket.writeAll(self.stdinFD, line)
        }
    }

    /// Ferme stdin (un serveur stdio s'arrête de lui-même), puis SIGTERM au groupe, puis SIGKILL après 3 s à ce
    /// qui reste du groupe (le `node` lancé par `npx` survit parfois à son parent).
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
