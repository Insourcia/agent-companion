import Foundation

/// Fonction `claude` du shell (spec multi-comptes, étape 4) : avant de lancer Claude Code, elle demande à l'app quel
/// profil utiliser (`agco profiles pick`) et pose `CLAUDE_CONFIG_DIR`. Un `CLAUDE_CONFIG_DIR` déjà posé est respecté.
/// Si l'app ne répond pas, `claude` part comme avant : la fonction ne bloque jamais le lancement.
///
/// Installée seulement sur demande, entre deux marqueurs du fichier de démarrage du shell, et retirée d'un coup.
public enum ShellHook {
    public static let begin = "# >>> Agent Companion : choix du profil Claude >>>"
    public static let end = "# <<< Agent Companion : choix du profil Claude <<<"

    /// `~/.zshrc` pour zsh (défaut de macOS), `~/.bashrc` pour bash.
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

    /// Une fonction ou un alias `claude` déjà défini dans le fichier, hors de notre bloc : le bloc, ajouté
    /// en fin de fichier, le remplacerait sans le dire. Rend la ligne trouvée.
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

    /// Ajoute (ou remplace) le bloc en fin de fichier. Rend vrai si le fichier a changé.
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

    /// Retire le bloc ; le reste du fichier ne bouge pas. Rend vrai si le fichier a changé.
    @discardableResult
    public static func uninstall(rc: String) throws -> Bool {
        guard let old = try? String(contentsOfFile: rc, encoding: .utf8), old.contains(begin) else { return false }
        try strip(old).write(toFile: rc, atomically: true, encoding: .utf8)
        return true
    }

    /// Le texte sans le bloc (ni la ligne vide qui le précède).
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
            "\((rc as NSString).lastPathComponent) définit déjà sa propre commande claude (« \(line) »). La fonction de l'app la remplacerait : rien n'a été ajouté."
        }
    }
}
