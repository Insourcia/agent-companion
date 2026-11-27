import AgtCore
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

/// Envoi d'une session d'un Mac à l'autre, sans l'espace : deux bacs à sable (expéditeur et collègue), un dépôt
/// git nu commun comme remote. Seuls la préparation (masquage, repères git) et l'import sont en jeu ici.
@Suite(.serialized) struct SessionSendTests {
    static func git(_ args: [String], in dir: String) throws {
        let r = Git.run(["-c", "user.name=Essai", "-c", "user.email=essai@exemple.fr", "-c", "init.defaultBranch=main"] + args, in: dir)
        guard r.status == 0 else { throw AgtError.internalError("git \(args.joined(separator: " ")) : \(r.out)") }
    }

    @Test func sessionTravelsMaskedAndResumesInTheColleaguesClone() throws {
        let sender = try LSandbox(), colleague = try LSandbox()
        // Dépôt de l'expéditeur, poussé sur un remote nu partagé, avec une branche de travail.
        let origin = sender.root.appendingPathComponent("origin.git").path
        try Self.git(["init", "--bare", origin], in: sender.root.path)
        let repo = sender.root.appendingPathComponent("code/projet-essai").path
        try Self.git(["init"], in: repo)
        try "a".write(toFile: repo + "/a.txt", atomically: true, encoding: .utf8)
        try Self.git(["add", "."], in: repo)
        try Self.git(["commit", "-m", "premier"], in: repo)
        try Self.git(["remote", "add", "origin", origin], in: repo)
        try Self.git(["push", "-u", "origin", "main"], in: repo)
        try Self.git(["checkout", "-b", "feature/x"], in: repo)
        try "b".write(toFile: repo + "/b.txt", atomically: true, encoding: .utf8)
        try Self.git(["add", "."], in: repo)
        try Self.git(["commit", "-m", "travail"], in: repo)

        let token = "glpat-" + String(repeating: "Zz9", count: 7)
        try sender.write("p1", T1, [sender.line("u1", nil, T1, "voici le jeton \(token), fichier \(repo)/a.txt"),
                                    sender.line("u2", "u1", T1, "suite")])
        let sub = sender.dir("p1").appendingPathComponent("\(T1)/subagents")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try (sender.line("s1", nil, T1, "sous-agent dans \(repo)")).write(to: sub.appendingPathComponent("agent-1.jsonl"), atomically: true, encoding: .utf8)
        try sender.ingester.fullScan()

        // Branche pas encore poussée : signalé, pas de branche à récupérer.
        let unpushed = try sender.transfer.prepareSend(T1, maskDoubtful: false)
        #expect(unpushed.git?.upstream == nil && unpushed.session.git?.branch == nil && unpushed.session.git?.pushed == false)
        try Self.git(["push", "-u", "origin", "feature/x"], in: repo)
        // Branche notée dans le transcript, jamais poussée mais dont le commit est déjà dans main (fusionnée, puis
        // supprimée du remote) : le collègue récupère main.
        try Self.git(["branch", "fusionnee", "main"], in: repo)
        let merged = try #require(Git.state(of: repo, branch: "fusionnee"))
        #expect(merged.branch == "fusionnee" && merged.upstream == nil && merged.containedIn == "main" && merged.pushed && merged.remoteBranch == "main")
        #expect(merged.dirty.isEmpty)
        let prep = try sender.transfer.prepareSend(T1, maskDoubtful: false)
        let s = prep.session
        #expect(prep.masked.count == 1 && s.masked == 1)
        #expect(s.git?.branch == "feature/x" && s.git?.pushed == true && s.git?.relDir == "" && s.git?.root == repo)
        #expect(s.files.map(\.path).sorted() == ["\(T1).jsonl", "\(T1)/subagents/agent-1.jsonl"])
        #expect(s.files.allSatisfy { !String(decoding: $0.data, as: UTF8.self).contains(token) })

        // Chez le collègue : son clone ailleurs, la branche récupérée, le transcript remappé vers son clone.
        let clone = colleague.root.appendingPathComponent("Dev/projet-essai").path
        try FileManager.default.createDirectory(atPath: (clone as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // Un remote en chemin local, comme ici, ne se clone pas depuis un envoi (`Git.clone` n'admet que https et ssh).
        try Self.git(["clone", origin, clone], in: colleague.root.path)
        let m = try #require(Git.matchingRemote(in: clone, url: s.git!.remote))
        let notes = Git.checkout(branch: "feature/x", remote: m.remote, commit: s.git!.commit, in: m.root)
        #expect(notes == ["branche feature/x créée depuis origin/feature/x"], "\(notes)")
        #expect(FileManager.default.fileExists(atPath: clone + "/b.txt"))

        let r = try colleague.transfer.importSession(s, profile: "p2", root: clone)
        #expect(r.action == "copie" && r.cwd == clone)
        // Le bac à sable écrit ses lignes avec des « / » échappés : on compare sous la forme lisible.
        func plain(_ u: URL) throws -> String { try String(contentsOf: u, encoding: .utf8).replacingOccurrences(of: "\\/", with: "/") }
        let imported = try plain(colleague.file("p2", T1, cwd: clone))
        #expect(imported.contains("\"cwd\":\"\(clone)\"") && imported.contains("\(clone)/a.txt") && !imported.contains(repo))
        let subImported = colleague.dir("p2", cwd: clone).appendingPathComponent("\(T1)/subagents/agent-1.jsonl")
        #expect(try plain(subImported).contains("sous-agent dans \(clone)"))
        #expect(r.resume_command == Queries.resumeCommand(sessionID: T1, configDir: colleague.root.appendingPathComponent("p2").path, cwd: clone))
        try colleague.ingester.fullScan()
        #expect(try colleague.count("SELECT count(*) FROM session_copies WHERE session_id=? AND is_subagent=0", [T1]) == 1)
        #expect(try colleague.transfer.importSession(s, profile: "p2", root: clone).action == "identique")

        // Un envoi forgé qui voudrait écrire hors du dossier projet est refusé.
        var evil = s
        evil.files.append(EnvoiFile(path: "../../../.zshrc", data: Data("x".utf8)))
        #expect(throws: AgtError.self) { try colleague.transfer.importSession(evil, profile: "p2", root: clone) }
        // Un sous-dossier qui sortirait du clone aussi : en remontant, en absolu, ou par un lien posé dans le dépôt.
        try FileManager.default.createSymbolicLink(atPath: clone + "/dehors", withDestinationPath: colleague.root.path)
        for rel in ["../..", "..", "sous/../..", "/tmp", "a\u{7}b", "dehors", "dehors/Library"] {
            var out = s
            out.git?.relDir = rel
            #expect(throws: AgtError.self, "\(rel)") { try colleague.transfer.importSession(out, profile: "p2", root: clone) }
        }
    }

    @Test func checkoutLeavesADivergedOrDirtyCloneAlone() throws {
        let sb = try LSandbox()
        let origin = sb.root.appendingPathComponent("o.git").path, a = sb.root.appendingPathComponent("a").path, b = sb.root.appendingPathComponent("b").path
        try Self.git(["init", "--bare", origin], in: sb.root.path)
        try Self.git(["clone", origin, a], in: sb.root.path)
        try "1".write(toFile: a + "/f", atomically: true, encoding: .utf8)
        try Self.git(["add", "."], in: a); try Self.git(["commit", "-m", "1"], in: a); try Self.git(["push", "origin", "HEAD:refs/heads/main"], in: a)
        try Self.git(["checkout", "-b", "w"], in: a); try Self.git(["push", "-u", "origin", "w"], in: a)
        try Self.git(["clone", origin, b], in: sb.root.path)
        try Self.git(["checkout", "-b", "w"], in: b)
        try "local".write(toFile: b + "/g", atomically: true, encoding: .utf8)
        try Self.git(["add", "."], in: b); try Self.git(["commit", "-m", "local"], in: b)
        #expect(Git.checkout(branch: "w", remote: "origin", commit: nil, in: b) == ["la branche locale w a des commits absents de origin/w : laissée telle quelle"])
        try Self.git(["checkout", "main"], in: b)
        try "sale".write(toFile: b + "/f", atomically: true, encoding: .utf8)
        #expect(Git.checkout(branch: "w", remote: "origin", commit: nil, in: b).first?.contains("changer de branche soi-même") == true)
    }
}
