import Foundation
import GRDB

/// Coût par projet (après la v1). Le coût d'une session vient de Claude Code (`cost_usd`, pour toute la session) ;
/// sur une période, il est réparti au prorata des tokens des messages de cette période.
public struct ProjectCost: Codable, Sendable, Hashable, Identifiable {
    public var id: String { project ?? "—" }
    public var project: String?
    public var sessions: Int
    public var tokens: Int64
    /// Nil quand aucune session du projet n'a de coût connu.
    public var costUSD: Double?
    public var projectName: String { project.map { ($0 as NSString).lastPathComponent } ?? "sans projet" }
}

public enum CostQueries {
    public static func byProject(_ db: Database, since: Int64, limit: Int = 50) throws -> [ProjectCost] {
        try Row.fetchAll(db, sql: """
            WITH per AS (
              SELECT session_id, SUM(COALESCE(tokens_in,0) + COALESCE(tokens_out,0)) AS t
              FROM messages WHERE ts >= ? GROUP BY session_id
            ), tot AS (
              SELECT m.session_id, SUM(COALESCE(m.tokens_in,0) + COALESCE(m.tokens_out,0)) AS t
              FROM messages m WHERE m.session_id IN (SELECT session_id FROM per) GROUP BY m.session_id
            )
            SELECT p.cwd AS project, count(*) AS n, SUM(per.t) AS tokens,
                   SUM(CASE WHEN s.cost_usd IS NOT NULL AND tot.t > 0 THEN s.cost_usd * per.t * 1.0 / tot.t END) AS cost
            FROM per JOIN tot ON tot.session_id = per.session_id
            JOIN sessions s ON s.id = per.session_id
            LEFT JOIN projects p ON p.id = s.project_id
            WHERE s.deleted_at IS NULL AND per.t > 0
            GROUP BY p.cwd
            ORDER BY COALESCE(cost, 0) DESC, tokens DESC
            LIMIT ?
            """, arguments: [since, limit]).map {
            ProjectCost(project: $0["project"], sessions: $0["n"], tokens: $0["tokens"] ?? 0, costUSD: $0["cost"])
        }
    }
}
