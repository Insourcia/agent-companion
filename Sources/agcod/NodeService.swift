import AgtCore
import Foundation

/// The peer-to-peer node (`Contents/Helpers/agco-node`, Go) launched, monitored and restarted by the daemon.
/// The daemon talks to it through its local socket, one JSON message per line.
///
/// - No orphans: the daemon holds the node's standard input through a pipe. The node exits when it closes, which
///   also happens when the daemon is killed outright. On a normal shutdown, the daemon terminates it as well.
/// - Restart: with a delay that doubles on each exit in quick succession (1 s, then up to 1 min).
/// - After each start, `onReady` restores what the node does not keep: admitted peers and open links.
final class NodeService: @unchecked Sendable {
    let binary: String?
    let dataDir: URL
    let socketPath: String
    let logURL: URL
    /// Relays chosen in the settings. Empty: the project's, compiled into the node.
    var relays: () -> [String] = { [] }
    var machineName: () -> String = { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }
    var onReady: (() -> Void)?

    private let lock = NSLock()
    private var process: Process?
    private var stdin: Pipe?
    private var wanted = false
    private var delay: TimeInterval = 1
    private var startedAt = Date.distantPast
    private let queue = DispatchQueue(label: "agcod.node")
    private var lastError: String?

    init(supportDir: URL, helpersDir: URL?) {
        let env = ProcessInfo.processInfo.environment
        let dir = supportDir.appendingPathComponent("pair-a-pair", isDirectory: true)
        dataDir = dir.appendingPathComponent("node", isDirectory: true)
        logURL = supportDir.appendingPathComponent("logs/node.log")
        if let p = env["AGT_NODE"], FileManager.default.isExecutableFile(atPath: p) {
            binary = p
        } else if let h = helpersDir?.appendingPathComponent("agco-node").path, FileManager.default.isExecutableFile(atPath: h) {
            binary = h
        } else {
            binary = nil
        }
        // A Unix socket path fits in 103 characters: under a data folder that is too deep (tests), it moves to
        // /tmp, under a name specific to this account. The node creates it as 600 and refuses one already in use.
        let preferred = dir.appendingPathComponent("node.sock").path
        socketPath = preferred.utf8.count <= 103 ? preferred : "/tmp/agco-node-\(getuid()).sock"
    }

    var available: Bool { binary != nil }

    var running: Bool { lock.withLock { process?.isRunning ?? false } }

    var status: (running: Bool, error: String?) { lock.withLock { (process?.isRunning ?? false, lastError) } }

    /// Launches the node if it is not running, and keeps it running.
    func ensureRunning() {
        lock.withLock { wanted = true }
        queue.async { self.launch() }
    }

    /// Restarts the node (relays changed): it exits, monitoring restarts it right away.
    func restart() {
        lock.withLock { delay = 0.2 }
        if let p = lock.withLock({ process }), p.isRunning { p.terminate() } else { ensureRunning() }
    }

    func stop() {
        let p: Process? = lock.withLock {
            wanted = false
            let p = process
            try? stdin?.fileHandleForWriting.close()
            stdin = nil
            return p
        }
        if let p, p.isRunning { p.terminate() }
    }

    private func launch() {
        lock.lock()
        guard wanted, process?.isRunning != true else { lock.unlock(); return }
        guard let binary else {
            lastError = L("peer-to-peer node missing from the app (Contents/Helpers/agco-node)")
            lock.unlock()
            AgtLog.shared.error("pair à pair : \(lastError!)")
            return
        }
        lock.unlock()
        do {
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            AgtLog.shared.error("pair à pair : dossier du nœud : \(error)")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["start", "--name", oneLine(machineName(), max: 80)]
        var env = ProcessInfo.processInfo.environment
        env["AGCO_NODE_DATA"] = dataDir.path
        env["AGCO_NODE_SOCKET"] = socketPath
        let r = relays()
        if r.isEmpty { env.removeValue(forKey: "AGCO_NODE_RELAYS") } else { env["AGCO_NODE_RELAYS"] = r.joined(separator: ",") }
        p.environment = env
        let pipe = Pipe()
        p.standardInput = pipe
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); p.standardOutput = h; p.standardError = h }
        p.terminationHandler = { [weak self] proc in self?.exited(proc) }
        do {
            try p.run()
        } catch {
            lock.withLock { lastError = L(format: "node launch: %@", "\(error)") }
            AgtLog.shared.error("pair à pair : lancement du nœud refusé (\(binary)) : \(error)")
            scheduleRelaunch()
            return
        }
        lock.withLock { process = p; stdin = pipe; startedAt = Date(); lastError = nil }
        AgtLog.shared.info("pair à pair : nœud lancé (pid \(p.processIdentifier)), socket \(socketPath)")
        if waitReady(timeout: 15) {
            onReady?()
        } else {
            lock.withLock { lastError = L("the node is not answering on its socket (see logs/node.log)") }
            AgtLog.shared.error("pair à pair : le nœud ne répond pas sur \(socketPath)")
            scheduleReadyCheck(for: p)
        }
    }

    /// The node runs but did not answer in time (busy Mac, daemon restarting): keep checking while this same process
    /// runs, and restore what it does not keep once it answers. Before, a slow start left the node without its teams
    /// until the next restart: nothing could be sent peer to peer and nothing said so, for an hour (2026-11-30).
    private func scheduleReadyCheck(for p: Process) {
        queue.asyncAfter(deadline: .now() + 5) {
            guard self.lock.withLock({ self.wanted && self.process === p }), p.isRunning else { return }
            guard self.waitReady(timeout: 15) else { return self.scheduleReadyCheck(for: p) }
            guard self.lock.withLock({ self.process === p }) else { return }
            self.lock.withLock { self.lastError = nil }
            AgtLog.shared.info("peer to peer: the node answers now (pid \(p.processIdentifier)), restoring its teams and links")
            self.onReady?()
        }
    }

    private func exited(_ proc: Process) {
        let again: Bool = lock.withLock {
            guard process === proc else { return false }
            process = nil
            try? stdin?.fileHandleForWriting.close()
            stdin = nil
            if Date().timeIntervalSince(startedAt) > 120 { delay = 1 }
            lastError = L(format: "node exited (code %@)", "\(proc.terminationStatus)")
            return wanted
        }
        AgtLog.shared.info("pair à pair : nœud sorti (code \(proc.terminationStatus))\(again ? ", relance" : "")")
        if again { scheduleRelaunch() }
    }

    private func scheduleRelaunch() {
        let d: TimeInterval = lock.withLock {
            let d = delay
            delay = min(max(delay * 2, 1), 60)
            return d
        }
        queue.asyncAfter(deadline: .now() + d) { self.launch() }
    }

    func waitReady(timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if (try? call("status", timeout: 2)) != nil { return true }
            guard lock.withLock({ wanted }) else { return false }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    enum Failure: Error, CustomStringConvertible {
        case unreachable(String), remote(String), protocolError(String)
        var description: String {
            switch self {
            case .unreachable(let s): L(format: "peer-to-peer node unreachable (%@)", s)
            case .remote(let s): NodeService.userMessage(s)
            case .protocolError(let s): L(format: "unreadable node response: %@", s)
            }
        }
    }

    /// Text of a `call` that got no response in time (`unreachable`).
    static func timeoutMessage(_ method: String) -> String { L(format: "timed out waiting for %@", method) }

    /// One request, one response. A long wait (`arrival`) ends if the connection closes.
    func call(_ method: String, _ params: [String: Any]? = nil, timeout: TimeInterval = 20) throws -> [String: Any] {
        guard let fd = UnixSocket.connect(path: socketPath, timeout: 2) else { throw Failure.unreachable(socketPath) }
        defer { close(fd) }
        let t = max(timeout, 0.001)
        var tv = timeval(tv_sec: Int(t), tv_usec: Int32((t - t.rounded(.down)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var req: [String: Any] = ["id": 1, "method": method]
        if let params { req["params"] = params }
        var data = try JSONSerialization.data(withJSONObject: req)
        data.append(0x0A)
        guard UnixSocket.writeAll(fd, data) else { throw Failure.unreachable(socketPath) }
        var lb = LineBuffer(limit: 16 << 20)
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { throw Failure.unreachable(Self.timeoutMessage(method)) }
            if n <= 0 { throw Failure.protocolError(L("connection closed without a response")) }
            for line in lb.append(Data(buf[0..<n])) {
                guard let o = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw Failure.protocolError(L("not an object")) }
                if let e = o["error"] as? String, !e.isEmpty { throw Failure.remote(e) }
                return o["result"] as? [String: Any] ?? [:]
            }
            if lb.overflowed { throw Failure.protocolError(L("response too long")) }
        }
    }

    /// Node errors are in English. Those that can reach the app (arrival through a link, mostly) go through a
    /// translated interface text here, like the rest of the daemon; the others stay as they are.
    static func userMessage(_ s: String) -> String {
        for (prefix, key) in userMessages where s.hasPrefix(prefix) {
            let rest = s.dropFirst(prefix.count)
            return rest.isEmpty ? L(key) : L(key) + rest
        }
        return s
    }

    static let userMessages: [(String, String)] = [
        ("wrong pairing code", "wrong pairing code"),
        ("this machine is not waiting for this nameplate", "this Mac is not waiting for this link"),
        ("invitation already used or expired", "invitation already used or expired"),
        ("the inviting machine's daemon is not responding", "the inviting Mac's daemon is not responding"),
        ("the inviting machine did not prepare the entry in time", "the inviting Mac did not prepare the entry in time"),
        ("inviting machine unreachable", "inviting Mac unreachable"),
        ("no machine is waiting for this code", "no Mac is waiting for this code"),
        ("unreadable payload", "the inviting Mac could not read the keys"),
        ("connection refused by the peer: it does not allow us", "connection refused: that Mac does not allow us"),
    ]
}
