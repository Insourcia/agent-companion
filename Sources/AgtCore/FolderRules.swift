import Foundation

/// Folder rule: `claude` started in `folder`, or anywhere below it, goes to the profile `profile` (for example
/// everything under `~/Work` on the work account). Kept as a JSON list in the `profiles.rules` setting, next to
/// `profiles.pinned`. The order of the choice is in `ProfilePicker.choose`: an explicit choice, the session being
/// resumed and the pinned profile come first.
public struct FolderRule: Codable, Sendable, Equatable, Hashable {
    /// Real path (symlinks resolved), without a trailing "/".
    public var folder: String
    public var profile: Int64
    public init(folder: String, profile: Int64) { self.folder = folder; self.profile = profile }
}

public enum FolderRules {
    public static let key = "profiles.rules"

    public static func decode(_ json: String?) -> [FolderRule] {
        guard let json, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([FolderRule].self, from: data)) ?? []
    }

    public static func encode(_ rules: [FolderRule]) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? e.encode(rules)) ?? Data("[]".utf8), as: UTF8.self)
    }

    /// Whether `path` is `folder` or lies below it, component by component: `/a/b2` is not below `/a/b`.
    public static func contains(_ folder: String, _ path: String) -> Bool {
        let f = components(folder), p = components(path)
        return f.count <= p.count && Array(p.prefix(f.count)) == f
    }

    static func components(_ path: String) -> [Substring] { path.split(separator: "/", omittingEmptySubsequences: true) }

    /// The rule whose folder is the longest prefix of `cwd`. Both sides go through `resolve` (real path by default),
    /// so a folder reached through a symlink matches the rule written for its target.
    public static func match(cwd: String, rules: [FolderRule], resolve: (String) -> String = normalizeCwd) -> FolderRule? {
        let here = resolve(cwd)
        return rules.map { (rule: $0, folder: resolve($0.folder)) }
            .filter { contains($0.folder, here) }
            .max { components($0.folder).count < components($1.folder).count }?.rule
    }

    /// Adds the rule, or gives its folder another profile: one rule per folder.
    public static func adding(_ rule: FolderRule, to rules: [FolderRule]) -> [FolderRule] {
        var out = rules.filter { $0.folder != rule.folder }
        out.append(rule)
        return out.sorted { $0.folder.localizedStandardCompare($1.folder) == .orderedAscending }
    }

    /// Removes the rule of `folder`, given as stored or as any path that resolves to it. Nil if there is none.
    public static func removing(_ folder: String, from rules: [FolderRule], resolve: (String) -> String = normalizeCwd) -> [FolderRule]? {
        let target = resolve(folder)
        let out = rules.filter { $0.folder != folder && $0.folder != target && resolve($0.folder) != target }
        return out.count == rules.count ? nil : out
    }
}
