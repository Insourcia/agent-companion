import CryptoKit
import Foundation

/// A Claude Code skill shipped in the app bundle (`Contents/Resources/skills/<name>`). The daemon copies it into the
/// `skills/` folder of every followed Claude Code profile, and replaces it when the bundled copy changes. A marker file
/// records that the folder is ours: a folder of the same name without it belongs to the user and is never touched.
public struct BundledSkill: Sendable, Hashable {
    public let name: String

    /// How to use the app, for sessions asked about it.
    public static let help = BundledSkill(name: "agent-companion")
    /// `/open-items`: the session works through the items left to do that the app keeps for it.
    public static let openItems = BundledSkill(name: "open-items")
    public static let all = [help, openItems]

    public static let marker = ".installed-by-agent-companion"
    /// Setting that turns the installation of every bundled skill off (`false`); on when absent. Named after the first one.
    public static let settingKey = "help_skill.enabled"

    public enum Outcome: String, Codable, Sendable {
        case installed, updated, current
        /// A folder of the same name the app did not install: left alone.
        case userOwned = "user_owned"
        case removed, absent
    }

    /// Bundled copy, if this `.app` has one (absent from `.build` executables).
    public func source(appBundle: String?) -> URL? {
        guard let appBundle else { return nil }
        let dir = URL(fileURLWithPath: appBundle).appendingPathComponent("Contents/Resources/skills/\(name)", isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("SKILL.md").path) ? dir : nil
    }

    /// Where the skill goes in a profile. `skills/` may be a link shared by several profiles: callers dedupe on
    /// `realTarget`.
    public func target(configDir: String) -> URL {
        URL(fileURLWithPath: configDir).appendingPathComponent("skills/\(name)", isDirectory: true)
    }

    public func realTarget(configDir: String) -> String {
        let skills = URL(fileURLWithPath: configDir).appendingPathComponent("skills", isDirectory: true).resolvingSymlinksInPath()
        return skills.appendingPathComponent(name).path
    }

    /// Digest of the copy's files (relative path and content), written in the marker: a change in any file, not only
    /// in the version number, replaces the installed copy.
    public static func digest(_ dir: URL) throws -> String {
        var h = SHA256()
        for rel in try files(dir) {
            h.update(data: Data(rel.utf8))
            h.update(data: Data([0]))
            h.update(data: try Data(contentsOf: dir.appendingPathComponent(rel)))
            h.update(data: Data([0]))
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Regular files under `dir`, as sorted relative paths, the marker excluded.
    static func files(_ dir: URL) throws -> [String] {
        let fm = FileManager.default
        let base = dir.resolvingSymlinksInPath().path
        guard let e = fm.enumerator(atPath: base) else { return [] }
        var out: [String] = []
        while let rel = e.nextObject() as? String {
            guard (rel as NSString).lastPathComponent != marker else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: base + "/" + rel, isDirectory: &isDir), !isDir.boolValue { out.append(rel) }
        }
        return out.sorted()
    }

    /// Digest recorded in an installed copy, nil if the folder is absent or not ours.
    public func installedDigest(configDir: String) -> String? {
        let m = target(configDir: configDir).appendingPathComponent(Self.marker)
        guard let s = try? String(contentsOf: m, encoding: .utf8) else { return nil }
        return s.split(separator: "\n").first { $0.hasPrefix("digest=") }.map { String($0.dropFirst("digest=".count)) }
    }

    /// Copies the skill into the profile, unless an up-to-date copy is there or the folder belongs to the user. The new
    /// copy is assembled next to the old one, then swapped in, so a session never reads a half-written skill.
    @discardableResult
    public func install(from source: URL, configDir: String, version: String = AgtIdentity.version) throws -> Outcome {
        let fm = FileManager.default
        let dest = target(configDir: configDir)
        let markerURL = dest.appendingPathComponent(Self.marker)
        let exists = fm.fileExists(atPath: dest.path)
        if exists && !fm.fileExists(atPath: markerURL.path) { return .userOwned }
        let sum = try Self.digest(source)
        if exists && installedDigest(configDir: configDir) == sum { return .current }

        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = dest.deletingLastPathComponent().appendingPathComponent(".\(name).staging-\(getpid())", isDirectory: true)
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for rel in try Self.files(source) {
                let to = staging.appendingPathComponent(rel)
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source.appendingPathComponent(rel), to: to)
            }
            let note = "Installed by Agent Companion. Turned off in Settings › Profiles; a folder without this file is left alone.\n"
            try Data("version=\(version)\ndigest=\(sum)\n\(note)".utf8).write(to: staging.appendingPathComponent(Self.marker))
            if exists {
                _ = try fm.replaceItemAt(dest, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: dest)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        return exists ? .updated : .installed
    }

    /// Removes the copy the app installed; a folder without the marker stays.
    @discardableResult
    public func remove(configDir: String) throws -> Outcome {
        let fm = FileManager.default
        let dest = target(configDir: configDir)
        guard fm.fileExists(atPath: dest.path) else { return .absent }
        guard fm.fileExists(atPath: dest.appendingPathComponent(Self.marker).path) else { return .userOwned }
        try fm.removeItem(at: dest)
        return .removed
    }
}
