import Foundation

/// Shell `claude` function (multi-account spec, step 4): before launching Claude Code, it asks the app which
/// profile to use (`agco profiles pick --shell`) and sets `CLAUDE_CONFIG_DIR`.
///
/// - `claude --account <name>` (or `--account=<name>`) starts on that profile. The option is consumed by the
///   function and never reaches Claude Code; an unknown name prints the profiles and starts nothing.
/// - A `CLAUDE_CONFIG_DIR` already set is respected (unless `--account` is given).
/// - Otherwise the app chooses (`ProfilePicker.choose`): the session being resumed (`--resume <id>`, `-r <id>`,
///   `--continue`, `-c`), the pinned profile, the folder rule, the most headroom.
/// - If the app does not answer, `claude` starts as before: the function never blocks the launch.
///
/// Installed only on request, between two markers in the shell startup file, and removed in one go. The block
/// carries a version: the app rewrites an older block in place at launch (`refresh`), so an update reaches the
/// terminals of those who installed it, at their next shell.
public enum ShellHook {
    public static let begin = "# >>> Agent Companion : choix du profil Claude >>>"
    public static let end = "# <<< Agent Companion : choix du profil Claude <<<"
    /// Behaviour of the block. 1: pinned profile, headroom, `--resume`, with no version line. 2: `--account`,
    /// `--continue`, folder rules, the limit warning. 3: `CLAUDE_CLIENT_PRESENCE_FILE`. 4: borrowed OAuth tokens are
    /// injected by `agco profiles launch`, never placed in the command line.
    public static let version = 4
    static let versionLine = "# version "
    /// Exit code of `agco profiles pick --shell` meaning "already explained, start nothing" (unknown account).
    public static let refusedCode: Int32 = 4

    /// `~/.zshrc` for zsh (macOS default), `~/.bashrc` for bash.
    public static func rcFile(home: String, shell: String? = ProcessInfo.processInfo.environment["SHELL"]) -> String {
        (home as NSString).appendingPathComponent((shell ?? "").hasSuffix("bash") ? ".bashrc" : ".zshrc")
    }

    /// The block, for zsh and bash (macOS ships bash 3.2: no arrays, `set -u` safe). The arguments are rebuilt in
    /// place in `$@`, one by one, so their quoting is untouched. `agco profiles pick --shell` prints the folder on
    /// its first line and, on the next ones, messages for the user (the limit warning, an unknown account). The
    /// name goes as `--account=<name>`, which takes a name starting with a dash; an empty name goes as
    /// `--account ""`, the only form the argument parser accepts for it.
    public static func block(agco: String) -> String {
        let notFound = shellPrintf(L("claude: the account “%@” could not be found (Agent Companion is not answering): Claude Code was not started."),
                                   argument: "\"$agco_account\"")
        return """
        \(begin)
        \(versionLine)\(version). Written by Agent Companion (Settings › Profiles, agco shell install): edits are lost at the next update.
        [ -n "${CLAUDE_CLIENT_PRESENCE_FILE:-}" ] || export CLAUDE_CLIENT_PRESENCE_FILE=\(shellQuoted(AgtPaths().presenceFile.path))
        claude() {
          local agco_bin=\(shellQuoted(agco)) agco_n=$# agco_a agco_want="" agco_named="" agco_account="" agco_resume="" agco_continue="" agco_rest=""
          local agco_out="" agco_code=0 agco_dir="" agco_nl=$'\\n'
          while [ "$agco_n" -gt 0 ]; do
            agco_a=$1; shift; agco_n=$((agco_n - 1))
            if [ -n "$agco_want" ]; then agco_account=$agco_a; agco_want=""; continue; fi
            if [ -z "$agco_rest" ]; then
              case "$agco_a" in
                --) agco_rest=1 ;;
                --account) agco_named=1; agco_want=1; continue ;;
                --account=*) agco_named=1; agco_account=${agco_a#--account=}; continue ;;
                -c|--continue) agco_continue=1 ;;
                --resume=*) agco_resume=${agco_a#--resume=} ;;
                -r|--resume) if [ "$agco_n" -gt 0 ]; then case "$1" in -*) ;; *) agco_resume=$1 ;; esac; fi ;;
              esac
            fi
            set -- "$@" "$agco_a"
          done
          if [ -n "$agco_named" ] || [ -z "${CLAUDE_CONFIG_DIR:-}" ]; then
            if [ -x "$agco_bin" ]; then
              if [ -n "$agco_named" ] && [ -n "$agco_account" ]; then
                agco_out="$("$agco_bin" profiles pick --shell --account="$agco_account" 2>/dev/null)"
              elif [ -n "$agco_named" ]; then
                agco_out="$("$agco_bin" profiles pick --shell --account "" 2>/dev/null)"
              elif [ -n "$agco_resume" ]; then
                agco_out="$("$agco_bin" profiles pick --shell --cwd="$PWD" --resume="$agco_resume" 2>/dev/null)"
              elif [ -n "$agco_continue" ]; then
                agco_out="$("$agco_bin" profiles pick --shell --cwd="$PWD" --continue 2>/dev/null)"
              else
                agco_out="$("$agco_bin" profiles pick --shell --cwd="$PWD" 2>/dev/null)"
              fi
              agco_code=$?
              agco_dir=${agco_out%%"$agco_nl"*}
              [ "$agco_dir" = "$agco_out" ] || printf '%s\\n' "${agco_out#*"$agco_nl"}" >&2
              [ "$agco_code" -ne \(refusedCode) ] || return 1
            elif [ -n "$agco_named" ] && [ -n "$agco_account" ] && [ -d "$HOME/.claude-$agco_account" ]; then
              agco_dir="$HOME/.claude-$agco_account"
            fi
            if [ -n "$agco_named" ] && [ -z "$agco_dir" ]; then
              \(notFound) >&2
              return 1
            fi
            if [ -n "$agco_dir" ]; then
              if [ -x "$agco_bin" ]; then
                "$agco_bin" profiles launch --config-dir "$agco_dir" -- "$@"
              else
                CLAUDE_CONFIG_DIR="$agco_dir" command claude "$@"
              fi
              return
            fi
          fi
          if [ -n "${CLAUDE_CONFIG_DIR:-}" ] && [ -x "$agco_bin" ]; then
            "$agco_bin" profiles launch --config-dir "$CLAUDE_CONFIG_DIR" -- "$@"
            return
          fi
          command claude "$@"
        }
        \(end)
        """
    }

    /// `printf` of a translated template whose `%@` is a shell word, without letting printf read the translation as
    /// a format.
    static func shellPrintf(_ template: String, argument: String) -> String {
        let parts = template.components(separatedBy: "%@")
        guard parts.count == 2 else { return "printf '%s\\n' \(shellQuoted(template))" }
        return "printf '%s%s%s\\n' \(shellQuoted(parts[0])) \(argument) \(shellQuoted(parts[1]))"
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

    /// What the installed block is: its version and the `agco` it calls.
    public struct Installed: Sendable, Equatable {
        public var version: Int
        public var agco: String?
    }

    public static func inspect(rc: String) -> Installed? {
        guard let text = try? String(contentsOfFile: rc, encoding: .utf8), let r = blockRange(text) else { return nil }
        return inspect(block: String(text[r]))
    }

    static func inspect(block: String) -> Installed {
        var v = 1
        if let line = block.split(separator: "\n").first(where: { $0.hasPrefix(versionLine) }) {
            v = Int(line.dropFirst(versionLine.count).prefix { $0.isNumber }) ?? 1
        }
        // Version 1 tests `[ -x <agco> ]`; later versions assign `agco_bin=<agco>`.
        let anchor = block.range(of: "agco_bin=") ?? block.range(of: "[ -x ")
        return Installed(version: v, agco: anchor.flatMap { shellWord(block[$0.upperBound...]) })
    }

    /// Reads back a word written by `shellQuoted`: bare, or between single quotes with `'\''` for a quote. Nil
    /// for a form it does not know (`$'…'`).
    static func shellWord(_ s: Substring) -> String? {
        var out = "", i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "'" {
                let start = s.index(after: i)
                guard let close = s[start...].firstIndex(of: "'") else { return nil }
                out += s[start..<close]
                i = s.index(after: close)
            } else if c == "\\" {
                i = s.index(after: i)
                guard i < s.endIndex else { return nil }
                out.append(s[i]); i = s.index(after: i)
            } else if c == "$" || c == "\"" {
                return nil
            } else if c == " " || c == "\n" || c == ";" {
                break
            } else {
                out.append(c); i = s.index(after: i)
            }
        }
        return out.isEmpty ? nil : out
    }

    /// The installed block is from an earlier version.
    public static func outdated(rc: String) -> Bool { inspect(rc: rc).map { $0.version < version } ?? false }

    /// Writes the block, in place if it is already there, otherwise at the end of the file. Returns true if the
    /// file changed.
    @discardableResult
    public static func install(rc: String, agco: String, force: Bool = false) throws -> Bool {
        if !force, let line = conflict(rc: rc) { throw Conflict(line: line, rc: rc) }
        let old = (try? String(contentsOfFile: rc, encoding: .utf8)) ?? ""
        var text = old
        if let r = blockRange(old) {
            text.replaceSubrange(r, with: block(agco: agco))
        } else {
            if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
            text += (text.isEmpty ? "" : "\n") + block(agco: agco) + "\n"
        }
        guard text != old else { return false }
        try write(text, to: rc)
        return true
    }

    /// Rewrites, in place, a block written by an earlier version, or one whose `agco` has gone (app moved). Keeps
    /// the `agco` of the installed block while it is still there: a copy of the app launched from elsewhere does
    /// not take the function over. Never installs a block that is not there. Returns true if the file changed.
    @discardableResult
    public static func refresh(rc: String, agco fallback: String) throws -> Bool {
        guard let installed = inspect(rc: rc) else { return false }
        let kept = installed.agco.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        guard installed.version < version || kept == nil else { return false }
        return try install(rc: rc, agco: kept ?? fallback, force: true)
    }

    /// Removes the block; the rest of the file is untouched. Returns true if the file changed.
    @discardableResult
    public static func uninstall(rc: String) throws -> Bool {
        guard let old = try? String(contentsOfFile: rc, encoding: .utf8), old.contains(begin) else { return false }
        try write(strip(old), to: rc)
        return true
    }

    /// Writes through a symlinked startup file (dotfiles kept in a repository) instead of replacing the link.
    static func write(_ text: String, to rc: String) throws {
        try text.write(toFile: URL(fileURLWithPath: rc).resolvingSymlinksInPath().path, atomically: true, encoding: .utf8)
    }

    /// From the start marker to the end marker included.
    static func blockRange(_ text: String) -> Range<String.Index>? {
        guard let b = text.range(of: begin), let e = text.range(of: end, range: b.upperBound..<text.endIndex) else { return nil }
        return b.lowerBound..<e.upperBound
    }

    /// The text without the block (nor the blank line before it).
    static func strip(_ text: String) -> String {
        guard let r = blockRange(text) else { return text }
        var head = String(text[..<r.lowerBound])
        var tail = String(text[r.upperBound...])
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
