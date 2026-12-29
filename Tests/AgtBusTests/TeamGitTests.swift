import AgtBus
import AgtCore
import Foundation
import Testing

/// Repository of a session folder, on real repositories set up in a temporary folder. Acme/app layout: a folder
/// containing the bare repository (`.bare`, pointed to by a `.git` file) and its worktrees stored below it.
/// Session 4621dd8b runs at the root of that folder, which is not a working tree: its card was missing.
@Suite(.serialized) struct TeamGitTests {
    /// git without the user's configuration (signing, hooks, templates): a throwaway test repository.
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

    /// New temporary folder, real path (`/private/var/…`, as git writes it). Left for the system to clean up,
    /// like the other tests.
    static func tempDir() throws -> URL {
        let fm = FileManager.default
        let raw = fm.temporaryDirectory.appendingPathComponent("agco-team-git-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let r = realpath(raw, nil) else { return URL(fileURLWithPath: raw) }
        defer { free(r) }
        return URL(fileURLWithPath: String(cString: r))
    }

    /// `<tmp>/app`: `.git` → `.bare` (bare repository, GitLab remote), worktrees `main` and `feat-x` (branch `feat/x`).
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

        // The 4621dd8b case: --show-toplevel fails here, the remote is read anyway.
        let info = try #require(TeamGit.info(cwd: app))
        #expect(info.remote == "gitlab.com/acme/app")
        #expect(info.root == app)
        #expect(info.branch == nil)
        #expect(Set(info.worktrees.map(\.path)) == [app + "/main", app + "/feat-x"])
        #expect(info.worktrees.first { $0.path == app + "/feat-x" }?.branch == "feat/x")
        #expect(info.relative(app + "/feat-x/apps/web/src/page.ts") == "apps/web/src/page.ts")
        #expect(info.relative(app + "/main/README.md") == "README.md")

        // A worktree, and a subfolder: the root is the worktree, with its branch.
        let wt = try #require(TeamGit.info(cwd: app + "/feat-x/apps/web"))
        #expect(wt.root == app + "/feat-x" && wt.branch == "feat/x" && wt.remote == "gitlab.com/acme/app")

        // Folder gone since (worktree deleted, subfolder removed): walk up to the parent that exists.
        let gone = try #require(TeamGit.info(cwd: app + "/feat-x/apps/web/supprime/plus-loin"))
        #expect(gone.root == app + "/feat-x")
        #expect(TeamGit.info(cwd: dir.path + "/nulle-part/x") == nil)

        // The card of a session started at the folder root: paths relative to the worktree, the worktree's branch.
        let i = TeamCardInput(session: "4621dd8b", title: "Contexte de l'assistant IA", titleOrigin: .claude, state: .live,
                              lastMessageAt: 1, sleptAt: nil, gitBranch: "main", firstPrompt: nil, summary: nil, tags: nil,
                              files: [app + "/feat-x/apps/web/src/page.ts"], cwd: app)
        let card = TeamCards.build(i, repo: info, person: "nina", name: "Nina", now: 0)
        #expect(card.files == ["apps/web/src/page.ts"] && card.branch == "feat/x" && card.repo == "gitlab.com/acme/app")
    }

    @Test func aFolderOutsideAnyRepoHasNoRepo() throws {
        let dir = try Self.tempDir()
        #expect(TeamGit.info(cwd: dir.path) == nil)
        // A repository with no remote is not shared.
        try Self.git(dir.path, ["init", "-q"])
        #expect(TeamGit.info(cwd: dir.path) == nil)
    }
}
