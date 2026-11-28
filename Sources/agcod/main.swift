import AgtCore
import AgtIngest
import AgtLifecycle
import Foundation

umask(0o077)
setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

let paths = AgtPaths()
do { try paths.ensureSupportDir() } catch {
    FileHandle.standardError.write((L(format: "agcod: cannot create the data folder: %@", "\(error)") + "\n").data(using: .utf8)!)
    exit(1)
}
AgtLog.shared.open(paths.daemonLog)
AgtLog.shared.echo = CommandLine.arguments.contains("--foreground")

// Single instance: exclusive lock on agcod.lock.
let lockFD = open(paths.supportDir.appendingPathComponent("agcod.lock").path, O_CREAT | O_RDWR, 0o600)
if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    AgtLog.shared.warn("un autre agcod tourne déjà, sortie")
    FileHandle.standardError.write((L("agcod: another daemon is already running") + "\n").data(using: .utf8)!)
    exit(0)
}

// No database: fresh install, whose initial settings are applied once the database is created.
let freshInstall = !FileManager.default.fileExists(atPath: paths.database.path)
let pool: GRDBPool
do {
    pool = try AgtDatabase.openWriter(paths: paths)
    if freshInstall { Hibernation.seedFreshInstall(pool) }
    try pool.write { db in
        for t in AgtSchema.liveTables { try db.execute(sql: "DELETE FROM \(t)") }
    }
} catch {
    AgtLog.shared.error("ouverture de la base : \(error)")
    FileHandle.standardError.write("agcod: \(error)\n".data(using: .utf8)!)
    // Exit successfully for a schema that is too recent: launchd must not restart in a loop.
    exit(error is AgtDatabaseError ? 0 : 1)
}

// `--ingest-once`: one full ingestion then exit (milestone 1 threshold measurement).
if CommandLine.arguments.contains("--ingest-once") {
    let ing = Ingester(db: pool, source: ClaudeCodeSource(), paths: paths)
    let t0 = Date()
    do {
        try ing.syncProfiles()
        let c = try ing.fullScan()
        print(String(format: "ingest-once elapsed_s=%.2f files=%d created=%d appended=%d rewritten=%d lines=%d inserted=%d dup=%d errors=%d bytes=%lld",
                     Date().timeIntervalSince(t0), c.files, c.created, c.appended, c.rewritten, c.lines, c.inserted, c.duplicates, c.errors, c.bytesRead))
        exit(0)
    } catch {
        print(L(format: "ingest-once: %@", "\(error)")); exit(1)
    }
}

let daemon = Daemon(paths: paths, db: pool)
daemon.registerCoreMethods()
Services.start(daemon)
do { try daemon.server.start() } catch {
    AgtLog.shared.error("socket : \(error)")
    exit(1)
}
AgtLog.shared.info("agcod \(AgtIdentity.version) (build \(daemon.app?.build ?? "hors paquet")) démarré, pid \(getpid()), schéma \(AgtSchema.version), signature \(daemon.signer ?? "aucune")")

for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        AgtLog.shared.info("arrêt demandé (signal \(sig))")
        daemon.server.stop()
        Services.bus?.shutdown()
        Services.mcpBridge?.stop()
        Services.node?.stop()
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}
dispatchMain()
