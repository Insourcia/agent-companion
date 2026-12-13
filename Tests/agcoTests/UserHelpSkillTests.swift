@testable import agco
import ArgumentParser
import Foundation
import Testing

/// The help skill (`Resources/bundle/skills/agent-companion`) cites interface labels in curly quotes and `agco`
/// commands in backticks. A renamed label or command must fail here, not mislead a session months later.
@Suite struct UserHelpSkillTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let skill = root.appendingPathComponent("Resources/bundle/skills/agent-companion")

    /// The skill's files, line breaks inside a paragraph joined: a label or a command may wrap.
    static func texts() throws -> [(file: String, text: String)] {
        let refs = try FileManager.default.contentsOfDirectory(atPath: skill.appendingPathComponent("references").path)
            .filter { $0.hasSuffix(".md") }.sorted().map { "references/\($0)" }
        return try (["SKILL.md"] + refs).map {
            let s = try String(contentsOf: skill.appendingPathComponent($0), encoding: .utf8)
            return ($0, s.replacingOccurrences(of: #"\n[ \t]*(?=\S)"#, with: " ", options: .regularExpression))
        }
    }

    static func matches(_ pattern: String, in s: String) -> [String] {
        let re = try! NSRegularExpression(pattern: pattern)
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range(at: 1), in: s).map { String(s[$0]) } }
    }

    /// Splits a command line like a shell would for these simple cases: spaces, and double quotes around one argument.
    static func words(_ line: String) -> [String] {
        var out: [String] = [], cur = "", quoted = false, started = false
        for c in line {
            if c == "\"" { quoted.toggle(); started = true }
            else if c == " " && !quoted { if started { out.append(cur) }; cur = ""; started = false }
            else { cur.append(c); started = true }
        }
        if started { out.append(cur) }
        return out
    }

    @Test func skillHasFrontMatter() throws {
        let s = try String(contentsOf: Self.skill.appendingPathComponent("SKILL.md"), encoding: .utf8)
        #expect(s.hasPrefix("---\nname: agent-companion\ndescription: "))
        for (_, text) in try Self.texts() {
            for ref in Self.matches(#"(references/[a-z-]+\.md)"#, in: text) {
                #expect(FileManager.default.fileExists(atPath: Self.skill.appendingPathComponent(ref).path), "\(ref)")
            }
        }
    }

    /// Every quoted label is an interface string: the English source keys are those of the French table.
    @Test func quotedLabelsExist() throws {
        let table = NSDictionary(contentsOf: Self.root.appendingPathComponent("Resources/bundle/fr.lproj/Localizable.strings")) as? [String: String]
        let keys = Set(try #require(table).keys)
        var missing: [String] = []
        for (file, text) in try Self.texts() {
            missing += Self.matches("“([^”]+)”", in: text).filter { !keys.contains($0) }.map { "\(file): “\($0)”" }
        }
        #expect(missing.isEmpty, "not interface strings: \(missing)")
    }

    /// Every `agco …` command parses, `<placeholders>` replaced by a value. `--help` counts when it exits cleanly.
    @Test func citedCommandsParse() throws {
        var count = 0
        var failed: [String] = []
        for (file, text) in try Self.texts() {
            for cmd in Self.matches("`(agco(?: [^`]*)?)`", in: text) where !cmd.contains("…") && !cmd.contains("<command>") {
                let line = cmd.replacingOccurrences(of: #"<[a-z]+>"#, with: "x", options: .regularExpression)
                let args = Array(Self.words(line).dropFirst())
                do {
                    _ = try AgtCommand.parseAsRoot(args)
                } catch where AgtCommand.exitCode(for: error) != .success {
                    failed.append("\(file): `\(cmd)` → \(AgtCommand.message(for: error))")
                }
                count += 1
            }
        }
        #expect(failed.isEmpty, "\(failed)")
        #expect(count > 30)
    }
}
