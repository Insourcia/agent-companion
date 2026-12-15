@testable import AgtCore
import Foundation
import Testing

/// Work left on this Mac only: reading git's output, and a real repository with a bare remote.
struct UnpushedTests {
    @Test func parsesRemoteHeads() {
        let out = "1111111111111111111111111111111111111111\trefs/heads/main\n2222222222222222222222222222222222222222\trefs/heads/feat/x\nbad line"
        #expect(Unpushed.parseHeads(out) == ["main": String(repeating: "1", count: 40), "feat/x": String(repeating: "2", count: 40)])
    }

    @Test func parsesTheStatus() {
        let st = Unpushed.parseStatus("## main...origin/main\0 M a.swift\0R  new.swift\0old.swift\0?? n.md\0")
        #expect(st.branch == "main")
        #expect(st.dirty == ["a.swift", "new.swift", "n.md"])
    }

    @Test func findsBranchesNotOnTheRemoteAndSkipsSquashMerges() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("unpushed-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        let remote = base + "/remote.git", work = base + "/work"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        func git(_ args: String..., in dir: String) throws {
            let r = Git.run(["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + args, in: dir)
            guard r.status == 0 else { throw NSError(domain: "git", code: Int(r.status), userInfo: [NSLocalizedDescriptionKey: "\(args): \(r.out)"]) }
        }
        func write(_ file: String, _ text: String) throws { try text.write(toFile: work + "/" + file, atomically: true, encoding: .utf8) }

        try git("init", "-q", "--bare", "-b", "main", remote, in: base)
        try git("clone", "-q", remote, work, in: base)
        try git("checkout", "-q", "-b", "main", in: work)
        try write("a.txt", "a\n"); try git("add", "a.txt", in: work); try git("commit", "-qm", "a", in: work)
        try git("push", "-q", "-u", "origin", "main", in: work)
        // Pushed, then one more commit.
        try git("checkout", "-q", "-b", "ahead", in: work)
        try write("b.txt", "b\n"); try git("add", "b.txt", in: work); try git("commit", "-qm", "b", in: work)
        try git("push", "-q", "-u", "origin", "ahead", in: work)
        try write("b.txt", "b2\n"); try git("commit", "-qam", "b2", in: work)
        // Never pushed.
        try git("checkout", "-q", "-b", "never", "main", in: work)
        try write("c.txt", "c\n"); try git("add", "c.txt", in: work); try git("commit", "-qm", "c", in: work)
        // Merged into main with squash, never pushed itself.
        try git("checkout", "-q", "-b", "squashed", "main", in: work)
        try write("d.txt", "d\n"); try git("add", "d.txt", in: work); try git("commit", "-qm", "d1", in: work)
        try write("d.txt", "d\nd2\n"); try git("commit", "-qam", "d2", in: work)
        try git("checkout", "-q", "main", in: work)
        try git("merge", "-q", "--squash", "squashed", in: work); try git("commit", "-qm", "squashed (#1)", in: work)
        try git("push", "-q", "origin", "main", in: work)
        // A file a closed session edited and left uncommitted.
        try write("a.txt", "a changed\n")

        let common = work + "/.git"
        let repo = try #require(Unpushed.scanRepo(common: common, roots: [work], sessionsByBranch: ["never": ["s1"]],
                                                  edits: [(work, [work + "/a.txt": ["s1"], work + "/b.txt": ["live"]])],
                                                  live: ["live"], since: 0))
        #expect(repo.remoteChecked)
        let byName = Dictionary(uniqueKeysWithValues: repo.branches.map { ($0.name, $0) })
        #expect(Set(byName.keys) == ["ahead", "never"])
        #expect(byName["ahead"]?.state == .ahead && byName["ahead"]?.commits == 1)
        #expect(byName["never"]?.state == .neverPushed && byName["never"]?.sessions == ["s1"])
        #expect(repo.uncommitted.map(\.files) == [["a.txt"]])
    }
}
