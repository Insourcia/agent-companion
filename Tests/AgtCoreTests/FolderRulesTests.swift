@testable import AgtCore
import Foundation
import Testing

/// Folder rules: which rule applies to the folder where claude starts. Paths are made up, except the symlink case,
/// which uses a temporary folder.
@Suite struct FolderRulesTests {
    let same: (String) -> String = { $0 }

    @Test func componentWisePrefix() {
        #expect(FolderRules.contains("/u/work", "/u/work"))
        #expect(FolderRules.contains("/u/work", "/u/work/app/src"))
        #expect(FolderRules.contains("/u/work/", "/u/work/app"), "a trailing slash changes nothing")
        #expect(!FolderRules.contains("/u/work", "/u/work2"), "a longer name is another folder")
        #expect(!FolderRules.contains("/u/work", "/u/wor"))
        #expect(!FolderRules.contains("/u/work/app", "/u/work"), "a parent is not below its child")
        #expect(FolderRules.contains("/", "/anything"), "the root holds everything")
    }

    @Test func theLongestFolderWins() {
        let rules = [FolderRule(folder: "/u/work", profile: 2), FolderRule(folder: "/u/work/oss", profile: 1), FolderRule(folder: "/u/perso", profile: 1)]
        #expect(FolderRules.match(cwd: "/u/work/app", rules: rules, resolve: same)?.profile == 2)
        #expect(FolderRules.match(cwd: "/u/work/oss/lib", rules: rules, resolve: same)?.profile == 1, "the deeper rule wins")
        #expect(FolderRules.match(cwd: "/u/work", rules: rules, resolve: same)?.profile == 2)
        #expect(FolderRules.match(cwd: "/u/work2", rules: rules, resolve: same) == nil)
        #expect(FolderRules.match(cwd: "/u", rules: rules, resolve: same) == nil)
        #expect(FolderRules.match(cwd: "/u/work/app", rules: [], resolve: same) == nil)
    }

    @Test func symlinksAreResolvedOnBothSides() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("agco-rules-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: root + "/real/work/app", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
        // The temporary folder itself goes through /var → /private/var: the rule is stored as a real path.
        let rule = FolderRule(folder: normalizeCwd(root + "/real/work"), profile: 2)
        #expect(FolderRules.match(cwd: root + "/link/work/app", rules: [rule])?.profile == 2, "reached through a link")
        #expect(FolderRules.match(cwd: root + "/real/work", rules: [FolderRule(folder: root + "/link/work", profile: 3)])?.profile == 3,
                "a rule written through a link")
        #expect(FolderRules.match(cwd: root + "/real", rules: [rule]) == nil)
    }

    @Test func oneRulePerFolderAndRemoval() {
        var rules = FolderRules.adding(FolderRule(folder: "/u/work", profile: 2), to: [])
        rules = FolderRules.adding(FolderRule(folder: "/u/perso", profile: 1), to: rules)
        rules = FolderRules.adding(FolderRule(folder: "/u/work", profile: 3), to: rules)
        #expect(rules == [FolderRule(folder: "/u/perso", profile: 1), FolderRule(folder: "/u/work", profile: 3)], "the folder gets the new profile")
        #expect(FolderRules.removing("/u/work", from: rules, resolve: same) == [FolderRule(folder: "/u/perso", profile: 1)])
        #expect(FolderRules.removing("/u/none", from: rules, resolve: same) == nil, "nothing to remove")
    }

    @Test func storedAsJSON() {
        let rules = [FolderRule(folder: "/u/work", profile: 2)]
        let json = FolderRules.encode(rules)
        #expect(json == #"[{"folder":"/u/work","profile":2}]"#)
        #expect(FolderRules.decode(json) == rules)
        #expect(FolderRules.decode(nil).isEmpty && FolderRules.decode("not json").isEmpty)
    }
}
