import Foundation
import GRDB

/// The items left to do of a session, handed to that session: `/open-items` typed in it, or the button next to the list
/// in the app, which goes through the session's queue (`RoomInbox.openItemsSource`).
public enum OpenItems {
    /// Items one per line with their number, preceded by a count and how far the conversation was read (`agco point
    /// list`, and what the session receives).
    public static func listing(_ points: [OpenPoint], readAt: Int64?, all: Bool = false) -> String {
        guard !points.isEmpty else { return L("No open items recorded for this session.") }
        let checked = points.filter(\.done).count
        var head = L(format: "%lld to do, %lld checked", points.count - checked, checked)
        if let readAt { head += " · " + L(format: "conversation read up to %@", date(readAt)) }
        let lines = points.filter { all || !$0.done }.map { p in
            "\(p.done ? "[x]" : "[ ]") id \(p.id)  \(p.text)\(p.origin == "user" ? " (" + L("written by you") + ")" : "")"
        }
        return ([head] + lines).joined(separator: "\n")
    }

    static func date(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "dd/MM/yyyy HH:mm"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// What a click sends to the session: the steps of the bundled `/open-items` skill, its injected command replaced
    /// by the list itself. Claude Code only runs a slash command that is typed, and typing into a tab could complete a
    /// draft or answer a permission request. nil when the skill does not have the expected shape.
    public static func request(skill: String, listing: String) -> String? {
        guard skill.hasPrefix("---\n"), let end = skill.range(of: "\n---\n") else { return nil }
        var injected = 0
        let body = skill[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n").map { line -> String in
                guard line.hasPrefix("!`") else { return line }
                injected += 1
                return listing
            }
            .joined(separator: "\n").replacingOccurrences(of: "$ARGUMENTS", with: "")
        guard injected == 1 else { return nil }
        return L("The user clicked “Work through these” next to the open items of this session, in Agent Companion. This is their request, as if they had typed /open-items here: follow the steps below. Begin the report of the last step with the first line above, the one with ☑️: the terminal does not show it.")
            + "\n\n" + body
    }

    /// Last request sent by the button: when it was asked, when the session took it (nil: still in its queue), and
    /// whether the turn it started has ended since (`Stop` and `StopFailure` hooks).
    public struct Request: Codable, Sendable, Hashable {
        public var askedAt: Int64
        public var takenAt: Int64?
        public var ended: Bool
        public init(askedAt: Int64, takenAt: Int64? = nil, ended: Bool = false) {
            self.askedAt = askedAt; self.takenAt = takenAt; self.ended = ended
        }
    }

    /// Where “Work through these” stands, for the button of the app and the one of the side panel.
    public enum Stage: String, Codable, Sendable {
        case ready
        /// Closed or asleep, or open but at rest without a watch: the daemon restarts it in its tab.
        case reopen
        /// Asked, not taken yet: the session is still in a turn, or about to start one.
        case queued
        /// The turn that took the request is still running.
        case working
    }

    /// `atRest`: neither in a turn nor in front of a question or a permission request.
    public static func stage(_ request: Request?, live: Bool, atRest: Bool, listening: Bool, now: Int64 = nowMs()) -> Stage {
        if let r = request {
            guard let at = r.takenAt else { return .queued }
            // Claude Code takes a few seconds to start the turn.
            if !r.ended, live, !atRest || now - at < 15_000 { return .working }
        }
        return !live || (!listening && atRest) ? .reopen : .ready
    }

    public static func lastRequest(_ db: Database, session: String) throws -> Request? {
        try Row.fetchOne(db, sql: """
            SELECT i.created_at, i.delivered_at, max(coalesce(h.stop_at, 0), coalesce(h.failure_at, 0)) > i.delivered_at AS ended
            FROM room_inbox i LEFT JOIN session_hooks h ON h.session_id=i.session_id
            WHERE i.session_id=? AND i.source=? ORDER BY i.id DESC LIMIT 1
            """, arguments: [session, RoomInbox.openItemsSource]).map {
            Request(askedAt: $0["created_at"], takenAt: $0["delivered_at"], ended: ($0["ended"] as Int?) == 1)
        }
    }

    /// Queues the request; one at a time, a second click replaces the first. The text is written when the session takes
    /// it (`RoomInbox.Pending.text` is only a label here): the list may have moved since the click.
    public static func ask(_ db: Database, session: String, now: Int64 = nowMs()) throws {
        try cancel(db, session: session)
        _ = try RoomInbox.post(db, room: RoomInbox.openItemsSource, session: session, author: "Agent Companion",
                               text: "/open-items", now: now, source: RoomInbox.openItemsSource)
    }

    /// Takes back a request the session has not taken yet. Returns false when there was none.
    @discardableResult
    public static func cancel(_ db: Database, session: String) throws -> Bool {
        try db.execute(sql: "DELETE FROM room_inbox WHERE session_id=? AND source=? AND delivered_at IS NULL",
                       arguments: [session, RoomInbox.openItemsSource])
        return db.changesCount > 0
    }
}
