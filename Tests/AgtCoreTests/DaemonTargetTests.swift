@testable import AgtCore
import Testing

struct DaemonTargetTests {
    let home = "/Users/alice"
    let installed = "/Applications/Agent Companion.app/Contents/Helpers/agcod"
    let built = "/Users/alice/Applications/Agent Companion.app/Contents/Helpers/agcod"
    let worktree = "/Users/alice/src/agent-companion/build/Agent Companion.app/Contents/Helpers/agcod"

    @Test func aDownloadedCopyTakesTheDaemonFromAnOlderOne() {
        // 2026-12-05: 0.5.15 downloaded to /Applications, the plist still on a 0.5.13 built in ~/Applications.
        #expect(DaemonTarget.needsRewrite(registered: built, mine: installed, registeredExists: true, home: home))
        #expect(!DaemonTarget.needsRewrite(registered: installed, mine: installed, registeredExists: true, home: home))
    }

    @Test func aMissingDaemonIsAlwaysReplaced() {
        #expect(DaemonTarget.needsRewrite(registered: built, mine: worktree, registeredExists: false, home: home))
        #expect(DaemonTarget.needsRewrite(registered: nil, mine: worktree, registeredExists: false, home: home))
    }

    @Test func aWorkingTreeBuildLeavesTheInstalledDaemonAlone() {
        #expect(!DaemonTarget.needsRewrite(registered: installed, mine: worktree, registeredExists: true, home: home))
        #expect(DaemonTarget.isInstalled(built, home: home) && !DaemonTarget.isInstalled(worktree, home: home))
    }

    @Test func aWorkingTreeBuildRegistersTheInstalledDaemon() {
        // 2026-12-22: plist deleted by `brew upgrade`, app reopened from a build folder.
        #expect(DaemonTarget.daemon(mine: worktree, installedDaemons: [installed], home: home) == installed)
        #expect(DaemonTarget.daemon(mine: worktree, installedDaemons: [], home: home) == worktree)
        #expect(DaemonTarget.daemon(mine: built, installedDaemons: [installed, built], home: home) == built)
        #expect(DaemonTarget.installedCandidates(home: home) == [installed, built])
    }
}
