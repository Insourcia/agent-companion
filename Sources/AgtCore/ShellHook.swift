import Foundation

/// Shell `claude` function (multi-account spec, step 4): before launching Claude Code, it asks the app which
/// profile to use (`agco profiles pick`) and sets `CLAUDE_CONFIG_DIR`. A `CLAUDE_CONFIG_DIR` already set is respected.
/// If the app does not answer, `claude` starts as before: the function never blocks the launch.
///
/// Installed only on request, between two markers in the shell startup file, and removed in one go.
public enum ShellHook {
    public static let begin = "# >>> Agent Companion : choix du profil Claude >>>"
    public static let end = "# <<< Agent Companion : choix du profil Claude <<<"

    /// `~/.zshrc` for zsh (macOS default), `~/.bashrc` for bash.
    public static func rcFile(home: String, shell: String? = ProcessInfo.processInfo.environment["SHELL"]) -> String {
        (home as NSString).appendingPathComponent((shell ?? "").hasSuffix("bash") ? ".bashrc" : ".zshrc")
    }

    public static func block(agco: String) -> String {
        """
        \(begin)
        claude() {
          if [ -z "${CLAUDE_CONFIG_DIR:-}" ] && [ -x \(shellQuoted(agco)) ]; then
            local agco_dir agco_resume="" agco_prev=""
            for agco_a in "$@"; do
              case "$agco_prev" in -r|--resume) agco_resume="$agco_a" ;; esac
              case "$agco_a" in --resume=*) agco_resume="${agco_a#--resume=}" ;; esac
              agco_prev="$agco_a"
            done
            if [ -n "$agco_resume" ]; then
              agco_dir="$(\(shellQuoted(agco)) profiles pick --quiet --resume "$agco_resume" 2>/dev/null)"
            else
              agco_dir="$(\(shellQuoted(agco)) profiles pick --quiet 2>/dev/null)"
            fi
            if [ -n "$agco_dir" ]; then
              CLAUDE_CONFIG_DIR="$agco_dir" command claude "$@"
              return
            fi
          fi
          command claude "$@"
        }
        \(end)
        """
    }

    /// A `claude` function or alias already defined in the file, outside our block: the block, appended
    /// at the end of the file, would silently override it. Returns the line found.
    public static func conflict(rc: String) -> String? {
        guard let text = try? String(contentsOfFile: rc, encoding: .utf8) else { return nil }
        let pattern = #"^\s*(function\s+claude\b|claude\s*\(\s*\)|alias\s+claude=)"#
        return strip(text).split(separator: "\n", omittingEmptySubsequences: false)
            .first { $0.range(of: pattern, options: .regularExpression) != nil }
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    public static func installed(rc: String) -> Bool {
        (try? String(contentsOfFile: rc, encoding: .utf8))?.contains(begin) ?? false
    }

    /// Appends (or replaces) the block at the end of the file. Returns true if the file changed.
    @discardableResult
    public static func install(rc: String, agco: String, force: Bool = false) throws -> Bool {
        if !force, let line = conflict(rc: rc) { throw Conflict(line: line, rc: rc) }
        let old = (try? String(contentsOfFile: rc, encoding: .utf8)) ?? ""
        var text = strip(old)
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        text += (text.isEmpty ? "" : "\n") + block(agco: agco) + "\n"
        guard text != old else { return false }
        try text.write(toFile: rc, atomically: true, encoding: .utf8)
        return true
    }

    /// Removes the block; the rest of the file is untouched. Returns true if the file changed.
    @discardableResult
    public static func uninstall(rc: String) throws -> Bool {
        guard let old = try? String(contentsOfFile: rc, encoding: .utf8), old.contains(begin) else { return false }
        try strip(old).write(toFile: rc, atomically: true, encoding: .utf8)
        return true
    }

    /// The text without the block (nor the blank line before it).
    static func strip(_ text: String) -> String {
        guard let b = text.range(of: begin), let e = text.range(of: end, range: b.upperBound..<text.endIndex) else { return text }
        var head = String(text[..<b.lowerBound])
        var tail = String(text[e.upperBound...])
        if tail.hasPrefix("\n") { tail.removeFirst() }
        if head.hasSuffix("\n\n") { head.removeLast() }
        return head + tail
    }

    public struct Conflict: Error, CustomStringConvertible {
        public let line: String, rc: String
        public var description: String {
            L(format: "%@ already defines its own claude command (“%@”). The app's function would replace it: nothing was added.",
              (rc as NSString).lastPathComponent, line)
        }
    }
}
