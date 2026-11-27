import Foundation
import GRDB

/// Exécution d'une tâche du moteur LLM, telle que la fiche et Quotas › Tâches de l'app la montrent.
public struct RunInfo: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64
    public var taskType: String
    public var sessionID: String?
    public var provider: String?
    public var model: String?
    public var status: String
    public var failure: String?
    public var tokensIn: Int?
    public var tokensOut: Int?
    public var costUSD: Double?
    public var trigger: String?
    public var startedAt: Int64?
    public var finishedAt: Int64?
    public var fallbackOf: Int64?

    init(row r: Row) {
        id = r["id"]; taskType = r["task_type"] ?? "?"; sessionID = r["session_id"]; provider = r["provider"]; model = r["model"]
        status = r["status"] ?? "?"; failure = r["failure_reason"]; tokensIn = r["tokens_in"]; tokensOut = r["tokens_out"]
        costUSD = r["cost_usd"]; trigger = r["trigger"]; startedAt = r["started_at"]; finishedAt = r["finished_at"]; fallbackOf = r["fallback_of"]
    }
}

/// Résultat d'analyse (rétrospective, rapport, nettoyage, doublons) avec l'exécution qui l'a produit.
public struct AnalysisInfo: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64
    public var kind: String
    public var scope: [String]
    public var markdown: String
    public var data: String?
    public var createdAt: Int64?
    public var model: String?
    public var provider: String?
    public var costUSD: Double?
}

extension Queries {
    /// Analyses qui portent sur la session (seule ou dans une sélection), les plus récentes d'abord.
    public static func analyses(_ db: Database, session id: String? = nil, kind: String? = nil, limit: Int = 50) throws -> [AnalysisInfo] {
        var sql = """
            SELECT a.*, r.model, r.provider, r.cost_usd FROM analysis_results a LEFT JOIN llm_runs r ON r.id=a.run_id WHERE 1=1
            """
        var args: [DatabaseValueConvertible] = []
        if let id { sql += " AND a.scope LIKE ?"; args.append("%\"\(id)\"%") }
        if let kind { sql += " AND a.kind=?"; args.append(kind) }
        sql += " ORDER BY a.id DESC LIMIT \(limit)"
        return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map { r in
            let scope = (r["scope"] as String?).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
            return AnalysisInfo(id: r["id"], kind: r["kind"] ?? "?", scope: scope, markdown: r["body_markdown"] ?? "", data: r["data"],
                                createdAt: r["created_at"], model: r["model"], provider: r["provider"], costUSD: r["cost_usd"])
        }
    }

    /// Dernière exécution de chaque type de tâche pour la session (pour « en cours » et « Échec … Relancer »).
    public static func latestRuns(_ db: Database, session id: String) throws -> [String: RunInfo] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT * FROM llm_runs WHERE id IN (SELECT max(id) FROM llm_runs WHERE session_id=? GROUP BY task_type)
            """, arguments: [id])
        return Dictionary(rows.map { r in let i = RunInfo(row: r); return (i.taskType, i) }, uniquingKeysWith: { a, _ in a })
    }

    /// Chaîne de replis d'une exécution : ses tentatives précédentes, de la première à la dernière.
    public static func attempts(_ db: Database, run id: Int64) throws -> [RunInfo] {
        var out: [RunInfo] = [], cur: Int64? = id
        while let c = cur, out.count < 20, let r = try Row.fetchOne(db, sql: "SELECT * FROM llm_runs WHERE id=?", arguments: [c]) {
            let i = RunInfo(row: r)
            out.append(i)
            cur = i.fallbackOf
        }
        return out.reversed()
    }

    /// Exécutions récentes, toutes sessions confondues (Quotas › Tâches de l'app).
    public static func runs(_ db: Database, failedOnly: Bool = false, limit: Int = 200) throws -> [RunInfo] {
        try Row.fetchAll(db, sql: "SELECT * FROM llm_runs \(failedOnly ? "WHERE status='echec'" : "") ORDER BY id DESC LIMIT \(limit)").map(RunInfo.init(row:))
    }
}
