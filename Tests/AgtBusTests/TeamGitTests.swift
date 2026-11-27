import AgtBus
import AgtCore
import Foundation
import Testing

/// Dépôt d'un dossier de session, sur de vrais dépôts posés dans un dossier temporaire. Disposition d'Acme/app :
/// un dossier qui contient le dépôt nu (`.bare`, pointé par un fichier `.git`) et ses worktrees rangés dessous.
/// La session 4621dd8b tourne à la racine de ce dossier, qui n'est pas un arbre de travail : sa carte manquait.
@Suite(.serialized) struct TeamGitTests {
    /// git sans la configuration de l'utilisateur (signature, hooks, modèles) : un dépôt d'essai jetable.
    @discardableResult
    static func git(_ dir: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        for k in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"] { env.removeValue(forKey: k) }
        env["GIT_AUTHOR_NAME"] = "Essai"; env["GIT_AUTHOR_EMAIL"] = "essai@example.com"
        env["GIT_COMMITTER_NAME"] = "Essai"; env["GIT_COMMITTER_EMAIL"] = "essai@example.com"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out; p.standardError = out
        try p.run()
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let s = String(decoding: d, as: UTF8.self)
        guard p.terminationStatus == 0 else { throw AgtError.internalError("git \(args.joined(separator: " ")) : \(s)") }
        return s
    }

    /// Dossier temporaire neuf, chemin réel (`/private/var/…`, comme git l'écrit). Laissé au ménage du système,
    /// comme les autres essais.
    static func tempDir() throws -> URL {
        let fm = FileManager.default
        let raw = fm.temporaryDirectory.appendingPathComponent("agco-team-git-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let r = realpath(raw, nil) else { return URL(fileURLWithPath: raw) }
        defer { free(r) }
        return URL(fileURLWithPath: String(cString: r))
    }

    /// `<tmp>/app` : `.git` → `.bare` (dépôt nu, remote GitLab), worktrees `main` et `feat-x` (branche `feat/x`).
    static func bareContainer() throws -> (dir: URL, app: String) {
        let fm = FileManager.default
        let dir = try tempDir()
        let src = dir.appendingPathComponent("source").path
        try fm.createDirectory(atPath: src, withIntermediateDirectories: true)
        try git(src, ["init", "-q", "-b", "main"])
        try "a\n".write(toFile: src + "/README.md", atomically: true, encoding: .utf8)
        try git(src, ["add", "README.md"])
        try git(src, ["commit", "-q", "-m", "départ"])
        try git(src, ["branch", "feat/x"])
        let app = dir.appendingPathComponent("app").path
        try fm.createDirectory(atPath: app, withIntermediateDirectories: true)
        try git(dir.path, ["clone", "-q", "--bare", src, app + "/.bare"])
        try "gitdir: ./.bare\n".write(toFile: app + "/.git", atomically: true, encoding: .utf8)
        try git(app, ["config", "remote.origin.url", "git@gitlab.com:acme/app.git"])
        try git(app, ["worktree", "add", "-q", app + "/main", "main"])
        try git(app, ["worktree", "add", "-q", app + "/feat-x", "feat/x"])
        try fm.createDirectory(atPath: app + "/feat-x/apps/web", withIntermediateDirectories: true)
        return (dir, app)
    }

    @Test func theFolderHoldingABareRepoAndItsWorktreesIsARepo() throws {
        let (dir, app) = try Self.bareContainer()

        // Le cas de 4621dd8b : --show-toplevel échoue ici, le remote se lit quand même.
        let info = try #require(TeamGit.info(cwd: app))
        #expect(info.remote == "gitlab.com/acme/app")
        #expect(info.root == app)
        #expect(info.branch == nil)
        #expect(Set(info.worktrees.map(\.path)) == [app + "/main", app + "/feat-x"])
        #expect(info.worktrees.first { $0.path == app + "/feat-x" }?.branch == "feat/x")
        #expect(info.relative(app + "/feat-x/apps/web/src/page.ts") == "apps/web/src/page.ts")
        #expect(info.relative(app + "/main/README.md") == "README.md")

        // Un worktree, et un sous-dossier : la racine est le worktree, avec sa branche.
        let wt = try #require(TeamGit.info(cwd: app + "/feat-x/apps/web"))
        #expect(wt.root == app + "/feat-x" && wt.branch == "feat/x" && wt.remote == "gitlab.com/acme/app")

        // Dossier disparu depuis (worktree supprimé, sous-dossier effacé) : on remonte au parent qui existe.
        let gone = try #require(TeamGit.info(cwd: app + "/feat-x/apps/web/supprime/plus-loin"))
        #expect(gone.root == app + "/feat-x")
        #expect(TeamGit.info(cwd: dir.path + "/nulle-part/x") == nil)

        // La carte d'une session lancée à la racine du dossier : chemins relatifs au worktree, branche du worktree.
        let i = TeamCardInput(session: "4621dd8b", title: "Contexte de l'assistant IA", titleOrigin: .claude, state: .vivante,
                              lastMessageAt: 1, sleptAt: nil, gitBranch: "main", firstPrompt: nil, summary: nil, tags: nil,
                              files: [app + "/feat-x/apps/web/src/page.ts"], cwd: app)
        let card = TeamCards.build(i, repo: info, person: "nina", name: "Nina", now: 0)
        #expect(card.files == ["apps/web/src/page.ts"] && card.branch == "feat/x" && card.repo == "gitlab.com/acme/app")
    }

    @Test func aFolderOutsideAnyRepoHasNoRepo() throws {
        let dir = try Self.tempDir()
        #expect(TeamGit.info(cwd: dir.path) == nil)
        // Un dépôt sans remote ne se partage pas.
        try Self.git(dir.path, ["init", "-q"])
        #expect(TeamGit.info(cwd: dir.path) == nil)
    }
}
