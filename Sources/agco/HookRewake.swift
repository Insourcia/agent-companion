import AgtCore
import AgtLive
import ArgumentParser
import Darwin
import Foundation

/// `agco hook rewake` : veille d'une session inactive, posée par `agco hook install` comme hook `asyncRewake` de
/// SessionStart et de Stop. Claude Code la laisse tourner sans rien afficher. Dès que le démon a un message pour la
/// session (fil qu'elle tient, salle), elle l'écrit sur stderr et se termine avec le code 2 : Claude Code réveille
/// alors le modèle avec ce texte, et le terminal n'en montre qu'une ligne (`HookInstaller.rewakeSummary`).
///
/// Une veille par processus Claude Code, pas par identifiant de session : après `/clear`, une compaction ou une
/// reprise, le même processus porte un nouvel identifiant, et Claude Code ne relaie plus la sortie de la veille de
/// l'ancien (constaté sur l'ancien bus le 2026-11-25). La nouvelle prend la place, l'ancienne le voit et s'efface.
/// Rien n'est accusé avant d'être écrit : un message vu par une veille remplacée reste dans la file.
///
/// Pourquoi un processus, alors que l'ancien bus a proscrit le guetteur en tâche de fond (fauché quand la machine
/// manque de mémoire) : celui-ci est relancé à chaque fin de tour par Stop, et s'il meurt, le pire cas est la remise
/// au tour suivant par UserPromptSubmit, comme sans veille.
struct HookRewakeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rewake",
        abstract: "Veille d'une session inactive (hook asyncRewake de SessionStart et Stop) : la réveille quand un message l'attend.",
        shouldDisplay: false)
    func run() throws { HookRewake.run() }
}

enum HookRewake {
    /// Secondes entre deux relevés : un appel au démon par une socket locale, sans tour de modèle.
    static let interval: TimeInterval = 5
    /// Arrêt de lui-même sous le délai du hook (`HookInstaller.rewakeTimeout`, 12 h).
    static let maxAge: TimeInterval = 11.5 * 3600

    static func run() -> Never {
        let input = FileHandle.standardInput.readData(upToCount: 1 << 20)
        guard let o = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              let sid = o["session_id"] as? String, !sid.isEmpty else { exit(0) }
        let owner = claudePID()
        let dir = AgtPaths().supportDir.appendingPathComponent("rewake", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Veilles tuées par un signal (terminal fermé) : leur fichier reste. Celui d'un processus disparu part ici.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] {
            if let pid = pid_t(name), !Processes.isAlive(pid) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
        let file = dir.appendingPathComponent("\(owner)")
        let me = "\(getpid()) \(sid)"
        // Stop tire à chaque fin de tour : une veille vivante pour la même session suffit.
        if let cur = holder(file), cur.sid == sid, Processes.isAlive(cur.pid) { exit(0) }
        guard (try? me.write(to: file, atomically: true, encoding: .utf8)) != nil else { exit(0) }

        var params: [String: JSONValue] = ["session": .string(sid), "wake": .bool(true)]
        if let cwd = o["cwd"] as? String, !cwd.isEmpty { params["cwd"] = .string(cwd) }
        let client = AgtClient()
        let start = Date()
        func mine() -> Bool { (try? String(contentsOf: file, encoding: .utf8)) == me }
        func leave(_ code: Int32) -> Never {
            if mine() { try? FileManager.default.removeItem(at: file) }
            exit(code)
        }
        while true {
            guard mine() else { exit(0) }                       // remplacée par la veille d'un nouvel identifiant
            guard Processes.isAlive(owner), Date().timeIntervalSince(start) < maxAge else { leave(0) }
            // Démon arrêté ou redémarré (mise à jour) : on réessaie sans bruit, la remise au tour suivant reste.
            if let r = try? client.call("rooms.inbox.take", .object(params), timeout: 10),
               let out = r["output"]?.stringValue, !out.isEmpty {
                guard mine() else { exit(0) }                   // remplacée pendant le relevé : rien n'est accusé
                FileHandle.standardError.write(Data((out + "\n").utf8))
                try? FileHandle.standardError.synchronize()
                if let ids = r["ids"], ids.arrayValue?.isEmpty == false { _ = try? client.call("rooms.inbox.ack", ["ids": ids], timeout: 10) }
                leave(2)
            }
            Thread.sleep(forTimeInterval: interval)
        }
    }

    /// Veille inscrite pour ce processus : « <pid> <session> ».
    static func holder(_ file: URL) -> (pid: pid_t, sid: String)? {
        guard let raw = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let parts = raw.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let pid = pid_t(parts[0]) else { return nil }
        return (pid, parts[1])
    }

    /// Le processus Claude Code qui a lancé le hook : le premier ancêtre nommé `claude`, sinon le parent direct.
    static func claudePID() -> pid_t {
        var pid = getppid()
        for _ in 0..<4 {
            guard let p = Processes.info(pid: pid) else { break }
            if p.comm.hasPrefix("claude") { return pid }
            guard p.ppid > 1 else { break }
            pid = p.ppid
        }
        return getppid()
    }
}
