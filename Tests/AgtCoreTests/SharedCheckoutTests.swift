@testable import AgtCore
import Foundation
import Testing

/// Live sessions editing the same checkout: checkout roots, grouping of edits, what counts as pending.
struct SharedCheckoutTests {
    @Test func parsesTheStatus() {
        let out = "## feature/x...origin/feature/x [ahead 2]\0 M Sources/A.swift\0R  Sources/New.swift\0Sources/Old.swift\0?? notes.md\0"
        let st = SharedCheckout.parseStatus(out)
        #expect(st.branch == "feature/x")
        #expect(st.dirty == ["Sources/A.swift", "Sources/New.swift", "notes.md"])
        #expect(SharedCheckout.parseStatus("## No commits yet on main\0?? a\0").branch == "main")
        #expect(SharedCheckout.parseStatus("## HEAD (no branch)\0").branch == nil)
    }

    @Test func findsTheRootOfACloneAndAWorktree() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString)").path
        let repo = base + "/repo", wt = base + "/wt"
        try FileManager.default.createDirectory(atPath: repo + "/.git", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: repo + "/Sources/Deep", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: wt, withIntermediateDirectories: true)
        try "gitdir: /elsewhere".write(toFile: wt + "/.git", atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: base) }
        var cache: [String: String?] = [:]
        #expect(SharedCheckout.root(of: repo + "/Sources/Deep/A.swift", cache: &cache) == repo)
        #expect(cache[repo + "/Sources"] == .some(repo))
        #expect(SharedCheckout.root(of: wt + "/B.swift", cache: &cache) == wt)
        #expect(SharedCheckout.root(of: base + "/loose.txt", cache: &cache) == nil)
    }

    @Test func keepsCheckoutsWithTwoEditorsAndWorkLeftUncommitted() throws {
        let edits = [
            SharedCheckout.Edit(session: "a", path: "/r/x.swift", at: 10),
            SharedCheckout.Edit(session: "a", path: "/r/y.swift", at: 30),
            SharedCheckout.Edit(session: "b", path: "/r/z.swift", at: 20),
            SharedCheckout.Edit(session: "c", path: "/other/w.swift", at: 5),
        ]
        let o = SharedCheckout.overlaps(edits) { $0.hasPrefix("/r/") ? "/r" : "/other" }
        #expect(Array(o.keys) == ["/r"])
        #expect(o["/r"]?["a"]?.at == 30)
        let r = try #require(o["/r"])

        let c = SharedCheckout.build(root: "/r", branch: "main", sessions: r, dirty: ["y.swift", "unrelated.md"])
        #expect(c?.members.map(\.session) == ["a", "b"])
        #expect(c?.member("a")?.pending == ["y.swift"])
        #expect(c?.member("b")?.pendingCount == 0)
        // Everything committed: nothing left to mix up.
        #expect(SharedCheckout.build(root: "/r", branch: "main", sessions: r, dirty: []) == nil)
        // git could not say: every edit counts.
        #expect(SharedCheckout.build(root: "/r", branch: nil, sessions: r, dirty: nil)?.member("b")?.pendingCount == 1)
    }
}
