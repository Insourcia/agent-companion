import Foundation
import GRDB

/// Rapport de diagnostic exportable (feuille de route B7) : de quoi comprendre un problème sans accès à la
/// machine. Jamais de transcript ; les chemins sont ramenés à `~`, les e-mails et ce qui a la forme d'un secret
/// connu sont masqués (par motifs : un secret d'une forme inconnue passerait, le rapport le dit), et les réglages des destinations et du moteur LLM ne montrent que s'ils
/// sont remplis. L'utilisateur peut tout relire avant de l'envoyer : c'est un fichier texte.
public enum Diagnostic {
    /// Masque ce qui ne doit pas sortir de la machine : chemins ramenés à `~`, secrets reconnus (`namedSecretPatterns`),
    /// puis e-mails (après les secrets : le mot de passe d'une URL `https://moi:mdp@hôte` n'est pas une adresse).
    /// Le texte de session passe d'abord par `Outbound.clean`, qui retire aussi les blocs privés et système.
    public static func redact(_ text: String, home: String = NSHomeDirectory()) -> String {
        var s = home.isEmpty ? text : text.replacingOccurrences(of: home, with: "~")
        for p in namedSecretPatterns {
            let ns = s as NSString
            let range = NSRange(location: 0, length: ns.length)
            guard p.regex.firstMatch(in: s, range: range) != nil else { continue }
            s = p.regex.stringByReplacingMatches(in: s, range: range, withTemplate: p.template)
        }
        let ns = s as NSString
        return emailRegex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length), withTemplate: "<e-mail>")
    }

    static let emailRegex = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)

    /// Motifs nommés des secrets reconnus, masqués en `<secret>`. Liste reprise de claude-mem
    /// (`src/utils/redaction.ts`, Apache-2.0, voir THIRD_PARTY_NOTICES.md), réécrite pour `NSRegularExpression`
    /// (pas de lookbehind non borné : le préfixe gardé passe par un groupe). Le premier motif qui prend une plage
    /// la masque ; les motifs génériques (clé = valeur) passent en dernier.
    public static let namedSecretPatterns: [(name: String, regex: NSRegularExpression, template: String)] = {
        let list: [(String, String, String)] = [
            ("private_key_pem", #"(?s)-----BEGIN (?:RSA |DSA |EC |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY(?: BLOCK)?-----.*?-----END (?:RSA |DSA |EC |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY(?: BLOCK)?-----"#, "<secret>"),
            ("url_credentials", #"(?i)\b([a-z][a-z0-9+.-]*://[^\s:/@'"<>]*:)[^\s/@'"<>]+(?=@)"#, "$1<secret>"),
            ("cookie_header", #"(?i)\b((?:set-)?cookie["']?\s{0,4}[:=]\s{0,4}["']?)[^\s"'\r\n][^\r\n"']{3,}"#, "$1<secret>"),
            ("aws_access_key", #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, "<secret>"),
            ("aws_secret_key", #"(?i)\b((?:aws_secret_access_key|SecretAccessKey)["']?\s{0,4}[:=]\s{0,4}["']?)[A-Za-z0-9/+=]{40}"#, "$1<secret>"),
            ("aws_session_token", #"(?i)\b((?:aws_session_token|SessionToken)["']?\s{0,4}[:=]\s{0,4}["']?)[A-Za-z0-9/+=]{100,}"#, "$1<secret>"),
            ("github_pat", #"\bgh[oprsu]_[A-Za-z0-9]{36}\b|\bgithub_pat_[A-Za-z0-9_]{82}\b"#, "<secret>"),
            ("anthropic_key", #"\bsk-ant-[A-Za-z0-9_-]{20,}"#, "<secret>"),
            ("openai_key", #"\bsk-(?!ant-)[A-Za-z0-9_-]{20,}"#, "<secret>"),
            ("slack_token", #"\b(?:xox[abeprs]|xapp)-[A-Za-z0-9-]{10,}"#, "<secret>"),
            ("jwt", #"\beyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#, "<secret>"),
            ("stripe_key", #"\b(?:(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{24,}|whsec_[A-Za-z0-9]{32,})\b"#, "<secret>"),
            ("google_api_key", #"\bAIza[0-9A-Za-z_-]{35}"#, "<secret>"),
            ("google_oauth_token", #"\bya29\.(?:c\.)?[0-9A-Za-z_-]{20,}"#, "<secret>"),
            ("gitlab_token", #"\bgl(?:pat|dt|rt)-[A-Za-z0-9_-]{20,}(?:\.[A-Za-z0-9_-]+)*"#, "<secret>"),
            ("huggingface_token", #"\bhf_[A-Za-z0-9]{30,}\b"#, "<secret>"),
            ("npm_token", #"\bnpm_[A-Za-z0-9]{36}\b"#, "<secret>"),
            ("docker_pat", #"\bdckr_pat_[A-Za-z0-9_-]{27,}"#, "<secret>"),
            ("linear_key", #"\blin_api_[A-Za-z0-9]{40}"#, "<secret>"),
            ("notion_token", #"\b(?:ntn_[A-Za-z0-9]{46}|secret_[A-Za-z0-9]{43})"#, "<secret>"),
            ("sendgrid_key", #"\bSG\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43}"#, "<secret>"),
            ("digitalocean_token", #"\bdo[opr]_v1_[a-f0-9]{64}\b"#, "<secret>"),
            ("shopify_token", #"\bshp(?:at|ca|pa|ss)_[a-fA-F0-9]{32}\b"#, "<secret>"),
            ("pypi_token", #"\bpypi-AgE[A-Za-z0-9_-]{50,}"#, "<secret>"),
            ("databricks_token", #"\bdapi[a-f0-9]{32}(?:-\d)?"#, "<secret>"),
            ("vault_token", #"\b(?:hvs\.[\w-]{90,120}|hvb\.[\w-]{138,300})"#, "<secret>"),
            ("nvidia_nim_key", #"\bnvapi-[A-Za-z0-9_-]{32,}"#, "<secret>"),
            ("groq_key", #"\bgsk_[A-Za-z0-9]{52}"#, "<secret>"),
            ("xai_key", #"\bxai-[A-Za-z0-9_]{80}"#, "<secret>"),
            ("perplexity_key", #"\bpplx-[A-Za-z0-9]{48}"#, "<secret>"),
            ("supabase_token", #"\bsbp_[a-f0-9]{40}"#, "<secret>"),
            ("sentry_token", #"\bsntry[us]_[A-Za-z0-9+/=_]{40,}"#, "<secret>"),
            ("grafana_token", #"\b(?:glsa_[A-Za-z0-9]{32}_[A-Fa-f0-9]{8}|glc_[A-Za-z0-9+/]{32,400}={0,2})"#, "<secret>"),
            ("postman_key", #"\bPMAK-[a-f0-9]{24}-[a-f0-9]{34}"#, "<secret>"),
            ("pulumi_token", #"\bpul-[a-f0-9]{40}"#, "<secret>"),
            ("doppler_token", #"\bdp\.pt\.[A-Za-z0-9]{43}"#, "<secret>"),
            ("heroku_key", #"\bHRKU-AA[0-9A-Za-z_-]{58}"#, "<secret>"),
            ("atlassian_token", #"\bATATT3[A-Za-z0-9_=-]{186}"#, "<secret>"),
            ("slack_webhook", #"(hooks\.slack\.com/(?:services|workflows|triggers)/T[A-Z0-9]+/[A-Z0-9]+/(?:[0-9]+/)?)[A-Za-z0-9]{20,}"#, "$1<secret>"),
            ("discord_webhook", #"(discord(?:app)?\.com/api/(?:v\d+/)?webhooks/[0-9]{17,20}/)[A-Za-z0-9_-]{60,}"#, "$1<secret>"),
            // Génériques, d'avant ce jeu de motifs : préfixes courts et « clé = valeur ».
            ("legacy_prefixes", #"\b(sk-[A-Za-z0-9_-]{8,}|ntn_[A-Za-z0-9]{8,}|secret_[A-Za-z0-9]{8,}|xox[a-z]-[A-Za-z0-9-]{8,}|gh[pousr]_[A-Za-z0-9]{8,}|glpat-[A-Za-z0-9_-]{8,})"#, "<secret>"),
            ("generic_keyed", #"(?i)(bearer|basic|token|api[_-]?key|password|passwd|secret|client_secret|access[_-]?key)(["'\s:=]+)[^\s"',<]{8,}"#, "$1$2<secret>"),
        ]
        return list.map { (name: $0.0, regex: try! NSRegularExpression(pattern: $0.1), template: $0.2) }
    }()

    /// Réglage montré tel quel, ou seulement « rempli » : destinations et moteur LLM (identifiants, chemins, clés),
    /// et toute valeur longue (bilan d'hibernation avec les titres des sessions, résultats d'auto-test).
    static func settingLine(_ key: String, _ value: String) -> String {
        let opaque = (key.hasPrefix("dest.") || key.hasPrefix("llm.")) && !key.hasSuffix(".enabled")
        if opaque { return "\(key) = (rempli)" }
        if value.count > 120 { return "\(key) = (rempli, \(value.count) caractères)" }
        return "\(key) = \(redact(value))"
    }

    /// Dernières lignes d'un journal, masquées.
    public static func tail(_ url: URL, lines n: Int) -> [String] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 200_000 ? size - 200_000 : 0)
        let text = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        return text.split(separator: "\n", omittingEmptySubsequences: true).suffix(n).map { redact(String($0)) }
    }

    /// Partie tirée de la base : profils, quotas, comptes, volumes, lignes non lues, réglages.
    public static func database(_ db: Database, now: Int64 = nowMs()) throws -> [String] {
        var out: [String] = []
        out.append("## Profils")
        for r in try Row.fetchAll(db, sql: """
            SELECT p.id, p.config_dir, p.label, p.enabled, p.account_uuid IS NOT NULL AS connected,
              (SELECT count(*) FROM profiles o WHERE o.id != p.id AND o.account_uuid = p.account_uuid) AS twins,
              (SELECT count(*) FROM profile_accounts a WHERE a.profile_id = p.id) AS accounts_seen,
              (SELECT max(read_at) FROM quota_readings q WHERE q.profile_id = p.id AND q.source = 'statusline') AS last_sl,
              (SELECT max(read_at) FROM quota_readings q WHERE q.profile_id = p.id AND q.source = 'endpoint') AS last_ep
            FROM profiles p ORDER BY p.id
            """) {
            let age = { (ms: Int64?) in ms.map { "il y a \(max(0, (now - $0) / 60_000)) min" } ?? "jamais" }
            out.append("- \(redact(r["label"] as String? ?? "?")) · \(redact(r["config_dir"])) · \((r["enabled"] as Int) == 1 ? "suivi" : "ignoré")"
                + " · \((r["connected"] as Int) == 1 ? "compte connecté" : "aucun compte")"
                + ((r["twins"] as Int) > 0 ? " · même compte qu'un autre dossier" : "")
                + ((r["accounts_seen"] as Int) > 1 ? " · \(r["accounts_seen"] as Int) comptes vus" : "")
                + " · statusline : \(age(r["last_sl"])) · relevé direct : \(age(r["last_ep"]))")
        }
        out.append("")
        out.append("## Base")
        for (label, sql) in [("sessions", "SELECT count(*) FROM sessions WHERE deleted_at IS NULL"),
                             ("copies de transcript", "SELECT count(*) FROM session_copies"),
                             ("messages", "SELECT count(*) FROM messages"),
                             ("sessions vivantes", "SELECT count(*) FROM live_processes"),
                             ("sessions endormies", "SELECT count(*) FROM sleep_states")] {
            out.append("- \(label) : \((try? Int.fetchOne(db, sql: sql)) ?? nil ?? 0)")
        }
        let errors = try Row.fetchAll(db, sql: "SELECT reason, count(*) AS n FROM ingest_errors GROUP BY reason ORDER BY n DESC LIMIT 15")
        out.append("- lignes de transcript non lues : \(errors.isEmpty ? "aucune" : errors.map { "\(redact($0["reason"] ?? "?")) (\($0["n"] as Int))" }.joined(separator: ", "))")
        out.append("")
        out.append("## Réglages")
        for r in try Row.fetchAll(db, sql: "SELECT key, value FROM settings ORDER BY key") {
            out.append("- " + settingLine(r["key"], r["value"] ?? ""))
        }
        return out
    }
}
