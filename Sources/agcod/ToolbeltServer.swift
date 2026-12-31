import AgtCore
import AgtLive
import AgtQuota
import Foundation
import GRDB
import Network
import Security

/// Page shown in iTerm2's toolbelt (`agco toolbelt install` registers it): sessions, prompt cache countdown and
/// quotas, with go-to-tab, wake and sleep. HTTP on 127.0.0.1 only, under a secret path: any web page open in a
/// browser can also send requests to 127.0.0.1, so the token is what keeps it from reading the sessions or acting.
final class ToolbeltServer: @unchecked Sendable {
    struct Setting: Codable, Equatable {
        var port: Int
        var token: String
    }

    static let settingKey = "toolbelt"
    static let defaultPort = 47815

    private let d: Daemon
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "agcod.toolbelt")
    private(set) var setting: Setting
    /// Two weeks of quota readings feed the measured pace: read at most every 5 minutes, not on every push.
    private let historyLock = NSLock()
    private var history: (at: Date, rows: [Int64: [String: [QuotaReading]]])?

    init(_ d: Daemon) {
        self.d = d
        if let s = d.setting(Self.settingKey, as: Setting.self), !s.token.isEmpty, (1...65535).contains(s.port) {
            setting = s
        } else {
            var bytes = [UInt8](repeating: 0, count: 24)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let token = Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            setting = Setting(port: Self.defaultPort, token: token)
            try? Services.saveSetting(d, Self.settingKey, setting)
        }
    }

    var url: String { "http://127.0.0.1:\(setting.port)/tb/\(setting.token)/" }

    func start() {
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(setting.port))!)
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { st in
                if case .failed(let e) = st { AgtLog.shared.error("toolbelt : écoute impossible sur \(self.setting.port) : \(e)") }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            AgtLog.shared.error("toolbelt : \(error)")
        }
    }

    // MARK: HTTP

    struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    /// Parses a complete request; nil while more bytes are needed.
    static func parse(_ buf: Data) -> Request? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return Request(method: "", path: "", headers: [:], body: Data()) }
        var headers: [String: String] = [:]
        for l in lines {
            guard let i = l.firstIndex(of: ":") else { continue }
            headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buf[end.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body.prefix(length)))
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c, Data())
    }

    private func receive(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { c.cancel(); return }
            var b = buf
            if let data { b.append(data) }
            if let req = Self.parse(b) {
                if req.method == "GET", self.route(req) == "/events" { self.openStream(c); return }
                // Handlers may run AppleScript for seconds: off the listener queue.
                DispatchQueue.global().async {
                    let (status, type, body) = self.respond(req)
                    self.send(c, status: status, type: type, body: body)
                }
            } else if done || error != nil || b.count > 1_000_000 {
                c.cancel()
            } else {
                self.receive(c, b)
            }
        }
    }

    private func send(_ c: NWConnection, status: Int, type: String, body: Data) {
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 500: "Internal Server Error"][status] ?? "Error"
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }

    /// Route under the secret prefix, or nil when the request may not reach the page: Host and Origin must designate
    /// this machine (DNS rebinding), and the path must carry the token.
    func route(_ r: Request) -> String? {
        func local(_ host: String) -> Bool { ["127.0.0.1", "localhost"].contains(host.lowercased()) }
        if let h = r.headers["host"], !local(String(h.split(separator: ":").first ?? "")) { return nil }
        if let o = r.headers["origin"], o != "null", !(URL(string: o)?.host.map(local) ?? false) { return nil }
        let prefix = "/tb/"
        guard r.path.hasPrefix(prefix) else { return nil }
        let rest = r.path.dropFirst(prefix.count)
        let token = String(rest.prefix { $0 != "/" })
        guard Self.same(token, setting.token) else { return nil }
        return String(rest.dropFirst(token.count).prefix { $0 != "?" })
    }

    /// Text searched for: `q` of the request's query string.
    static func searched(_ r: Request) -> String {
        let q = URLComponents(string: r.path)?.queryItems?.first { $0.name == "q" }?.value ?? ""
        return String(q.prefix(200))
    }

    func respond(_ r: Request) -> (Int, String, Data) {
        guard let route = route(r) else { return (404, "text/plain", Data()) }
        do {
            switch (r.method, route) {
            case ("GET", "/"), ("GET", ""):
                return (200, "text/html; charset=utf-8", Data(ToolbeltPage.current().html.utf8))
            case ("GET", "/state"):
                return (200, "application/json", try JSONEncoder.agtLine.encode(try state()))
            case ("GET", "/search"):
                return (200, "application/json", try JSONEncoder.agtLine.encode(try search(Self.searched(r))))
            case ("POST", "/action"):
                // A JSON body forces a CORS preflight from any other origin, which this server never answers.
                guard r.headers["content-type"]?.hasPrefix("application/json") == true else { return (400, "text/plain", Data()) }
                let p = try JSONDecoder().decode(JSONValue.self, from: r.body)
                return (200, "application/json", try JSONEncoder.agtLine.encode(try action(p)))
            default:
                return (404, "text/plain", Data())
            }
        } catch {
            let body = (try? JSONEncoder.agtLine.encode(JSONValue.object(["error": .string("\(error)")]))) ?? Data()
            return (500, "application/json", body)
        }
    }

    // MARK: push

    /// Open `/events` streams (Server-Sent Events): one per toolbelt, so one per iTerm2 window.
    private var streams: [ObjectIdentifier: NWConnection] = [:]
    private var pingTimer: DispatchSourceTimer?

    /// Tables whose change can alter the panel. Not `messages`: a working session writes there several times a
    /// second, and what the panel shows of it (cache deadline, context) also moves `sessions`.
    static let watchedTables: Set<String> = ["live_processes", "sessions", "sleep_states", "session_hooks", "quota_readings", "profiles",
                                             "open_points", "room_inbox"]

    private func openStream(_ c: NWConnection) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\nretry: 2000\n\n"
        let key = ObjectIdentifier(c)
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.queue.async { self?.streams.removeValue(forKey: key) }
            default: break
            }
        }
        streams[key] = c
        c.send(content: Data(head.utf8), completion: .contentProcessed { e in if e != nil { c.cancel() } })
        // The client never sends anything more: a read that ends means the panel went away.
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, error in if done || error != nil { c.cancel() } }
        if pingTimer == nil {
            // A comment every 20 s: a stream whose panel is gone fails to send and is dropped.
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 20, repeating: 20)
            t.setEventHandler { [weak self] in self?.push(": ping\n\n") }
            t.resume()
            pingTimer = t
        }
    }

    private func push(_ text: String) {
        for c in streams.values {
            c.send(content: Data(text.utf8), completion: .contentProcessed { e in if e != nil { c.cancel() } })
        }
    }

    /// Called with the tables of each coalesced `db.changed` (every 250 ms at most).
    func changed(_ tables: [String]) {
        guard !Self.watchedTables.isDisjoint(with: tables) else { return }
        queue.async { self.push("data: changed\n\n") }
    }

    /// Agent Companion session shown in the current iTerm2 tab, "" when that tab holds none.
    private func focusedSession() -> String {
        Services.toolbeltFocus.current.flatMap { Services.live?.session(inTerminal: $0) } ?? ""
    }

    /// The current tab changed: the panel moves its highlight, nothing else is read again.
    func focusChanged() {
        queue.async { self.push("event: tab\ndata: \(self.focusedSession())\n\n") }
    }

    /// The user looks at another session, or at another application: the row on screen stops being "to read" at once,
    /// before the visit is recorded (`LiveService.readAfter`).
    func shownChanged() {
        queue.async { self.push("event: seen\ndata: \(Services.live?.shownSession() ?? "")\n\n") }
    }

    /// Background colours of the current tab, for both appearances: the page picks one and its text colours.
    private func theme() -> JSONValue {
        guard let t = Services.toolbeltFocus.theme else { return .null }
        func json(_ c: ITermTheme.Color) -> JSONValue { .object(["css": .string(c.css), "dark": .bool(c.isDark)]) }
        return .object(["light": json(t.light), "dark": json(t.dark)])
    }

    func themeChanged() {
        queue.async {
            guard let data = try? JSONEncoder().encode(self.theme()) else { return }
            self.push("event: theme\ndata: \(String(decoding: data, as: UTF8.self))\n\n")
        }
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: content

    private func quotaHistory(_ now: Date) -> [Int64: [String: [QuotaReading]]] {
        historyLock.lock(); defer { historyLock.unlock() }
        if let h = history, now.timeIntervalSince(h.at) < 300 { return h.rows }
        let rows = (try? d.db.read { try QuotaQueries.history($0, days: QuotaRhythm.days) }) ?? [:]
        history = (now, rows)
        return rows
    }

    private func row(_ s: SessionSummary, _ cache: PromptCache?, _ now: Date) -> JSONValue {
        var o: [String: JSONValue] = ["id": .string(s.id), "title": .string(s.title), "project": .string(s.projectName),
                                      "state": .string(s.state.rawValue)]
        if let st = s.liveStatus { o["status"] = .string(st) }
        if let w = s.waitingFor { o["waiting"] = .string(Waiting.label(w)) }
        if s.isUnread { o["unread"] = .bool(true) }
        if s.isStalled { o["stalled"] = .bool(true) }
        if s.isOpenCode { o["no_sleep"] = .bool(true) }
        if let at = s.sleptAt { o["slept_at"] = .int(at) }
        if let at = s.wakeAt { o["wake_at"] = .string(ScheduledWake.time(at)) }
        if s.isArchived { o["archived"] = .bool(true) }
        if let at = s.lastMessageAt { o["last_at"] = .int(at) }
        // When it last changed state, which orders the open sessions (`ToolbeltPage`): unlike its last message, this
        // stays put while it works.
        if s.state.isLive, let at = s.statusSince ?? s.lastMessageAt ?? s.startedAt { o["since"] = .int(at) }
        if let c = cache, PromptCacheWatch.watched(s), c.deadline > now {
            o["cache_deadline"] = .int(Int64(c.deadline.timeIntervalSince1970 * 1000))
            o["cache_window"] = .int(Int64(c.countdownWindow * 1000))
            if c.endsInCompaction { o["compaction"] = .bool(true) }
        }
        return .object(o)
    }

    /// Items left to do of an open session, and where its “Work through these” button stands: the page shows those of
    /// the current tab. Sent with every open session, so that changing tabs waits for nothing.
    private static func todo(_ db: Database, _ s: SessionSummary) throws -> [String: JSONValue] {
        let left = try Queries.openPoints(db, session: s.id).filter { !$0.done }
        guard !left.isEmpty else { return [:] }
        var o: [String: JSONValue] = ["todo": .array(left.map { ["id": .int($0.id), "text": .string($0.text)] })]
        // Sessions of another agent have neither the hooks nor the command.
        if !OpenCode.isSessionID(s.id) {
            let stage = OpenItems.stage(try OpenItems.lastRequest(db, session: s.id), live: true, atRest: s.liveStatus != "busy" && !s.isWaiting,
                                        listening: s.pid.map { WatchFiles.isListening(session: s.id, pid: $0) } ?? true)
            o["work"] = .string(stage.rawValue)
        }
        return o
    }

    /// Rows a search shows at most, names first: the column is narrow, and another word narrows the search better than scrolling.
    static let searchLimit = 30

    /// Every session that can still be opened, by name then by message. `counts` and `total` cover all of them, `names` and `messages` the first ones.
    func search(_ query: String) throws -> JSONValue {
        let now = Date()
        let (found, caches) = try d.db.read { db -> (FoundSessions, [String: PromptCache]) in
            let f = try Queries.findSessions(db, query: query)
            let live = (f.byName + f.byMessage).map(\.session).filter(\.state.isLive).map(\.id)
            return (f, try CacheDismissals.loadVisible(db, sessionIDs: live))
        }
        func json(_ f: FoundSessions.Found) -> JSONValue {
            guard case .object(var o) = row(f.session, caches[f.session.id], now) else { return .null }
            if let e = f.excerpt { o["excerpt"] = .string(e) }
            return .object(o)
        }
        let names = found.byName.prefix(Self.searchLimit).map(json)
        let messages = found.byMessage.prefix(Self.searchLimit - names.count).map(json)
        func count(_ scope: SessionFilter.Scope) -> JSONValue { .int(Int64(found.byName.filter { scope.contains($0.session) }.count)) }
        return .object(["names": .array(names), "messages": .array(messages), "invalid": .bool(found.invalidQuery), "total": .int(Int64(found.total)),
                        "counts": .object(["live": count(.live), "asleep": count(.asleep), "stopped": count(.stopped), "archived": count(.archived),
                                           "messages": .int(Int64(found.byMessage.count))])])
    }

    func state() throws -> JSONValue {
        let now = Date()
        let (live, asleep, caches, todo) = try d.db.read { db -> ([SessionSummary], [SessionSummary], [String: PromptCache], [String: [String: JSONValue]]) in
            var lf = SessionFilter(); lf.scope = .live
            var af = SessionFilter(); af.scope = .asleep; af.limit = 30
            let live = try Queries.sessions(db, filter: lf)
            return (live, try Queries.sessions(db, filter: af), try CacheDismissals.loadVisible(db, sessionIDs: live.map(\.id)),
                    Dictionary(try live.map { ($0.id, try Self.todo(db, $0)) }, uniquingKeysWith: { a, _ in a }))
        }
        // Read straight from the readings: `quota.status` also records projections, a write per call.
        let labels = Dictionary(Services.quotaProfiles(d).map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
        let current = (try? d.db.read { try QuotaQueries.current($0) }) ?? []
        let hist = quotaHistory(now)
        let resets = (try? d.db.read { try LimitResetReminder.read($0) }) ?? [:]
        let quotas: [JSONValue] = current.compactMap { c in
            guard let label = labels[c.profileID], !c.windows.isEmpty else { return nil }
            let reset = resets[c.profileID].flatMap { $0.expiresAt > Int64(now.timeIntervalSince1970 * 1000) ? $0.expiresAt : nil }
            return .object(["label": .string(label), "limit_reset": reset.map { .int($0) } ?? .null, "windows": .array(c.windows.map { w in
                var o: [String: JSONValue] = ["window": .string(w.window), "utilization": .double(w.utilization)]
                if let r = w.resetsAt { o["resets_at"] = .int(r) }
                // Same pace as the app's Quotas view: remaining minus the steady rhythm, in points.
                let readAt = c.windowReadAt[w.window] ?? c.readAt
                let a = QuotaQueries.adaptation(w, readAt: readAt, history: hist[c.profileID]?[w.window] ?? [], now: now)
                if let f = QuotaForecast(window: w.window, utilization: w.utilization, resetsAt: w.resetsAt, readAt: readAt,
                                         cycleStart: a.cycleStart.map { Int64($0.timeIntervalSince1970 * 1000) }, rhythm: a.rhythm?.perHour) {
                    if f.isOld(at: now) {
                        o["read"] = .string(QuotaText.readDate(f.observedAt, now: now))
                    } else {
                        o["pace"] = .double((f.paceDelta * 10).rounded() / 10)
                    }
                    o["remaining"] = .double((f.remaining * 10).rounded() / 10)
                    // Same verdict as the menu bar dot: on track, tight, at risk, or a reading too old to tell.
                    let five = w.window == "five_hour"
                    if let v = QuotaVerdicts.verdict(session: five ? f : nil, weekly: five ? nil : f, now: now) {
                        o["level"] = .string(v.level.rawValue)
                    }
                }
                return .object(o)
            })])
        }.sorted { ($0["label"]?.stringValue ?? "") < ($1["label"]?.stringValue ?? "") }
        return .object(["page": .string(ToolbeltPage.current().version),
                        "now": .int(Int64(now.timeIntervalSince1970 * 1000)), "focused": .string(focusedSession()),
                        "seen": .string(Services.live?.shownSession() ?? ""), "theme": theme(),
                        "live": .array(live.map { s in
                            guard case .object(let o) = row(s, caches[s.id], now) else { return .null }
                            return .object(o.merging(todo[s.id] ?? [:]) { a, _ in a })
                        }),
                        "asleep": .array(asleep.map { row($0, nil, now) }),
                        "quotas": .array(quotas)])
    }

    /// Actions go through the same methods as the app. When the daemon may not drive the terminal, the
    /// AppleScript goes to the app, which holds the permission (`toolbelt.handoff` event).
    func action(_ p: JSONValue) throws -> JSONValue {
        guard let id = p["id"]?.stringValue, !id.isEmpty else { throw AgtError.invalid("id expected") }
        let method: String
        var params: [String: JSONValue] = ["id": .string(id), "local_ok": .bool(true)]
        switch p["action"]?.stringValue {
        case "open": method = "sessions.open"
        case "wake": method = "sessions.wake"
        case "sleep": method = "sessions.sleep"; params["wait_idle"] = .bool(true)
        case "dismiss_cache": method = "caches.dismiss"
        case "check", "uncheck":
            guard let point = p["point"]?.intValue else { throw AgtError.invalid("point expected") }
            method = "point.set"; params["point"] = .int(point); params["action"] = .string(p["action"]?.stringValue == "check" ? "done" : "undo")
        case "work": method = "open_items.work"; params["reopen"] = .bool(p["reopen"]?.boolValue ?? false)
        case "cancel_work": method = "open_items.cancel"
        default: throw AgtError.invalid("unknown action")
        }
        let r = try d.server.invoke(method, .object(params))
        var scripts: [String] = []
        if let s = r["applescript"]?.stringValue { scripts.append(s) }
        scripts += r["applescripts"]?.stringArray ?? []
        if !scripts.isEmpty {
            d.server.broadcast(AgtEvent(event: "toolbelt.handoff", data: .object([
                "scripts": .array(scripts.map { .string($0) }), "terminal_bundle": r["terminal_bundle"] ?? .null])))
        }
        return .object(["ok": .bool(true)])
    }
}

extension Services {
    nonisolated(unsafe) static var toolbelt: ToolbeltServer?

    /// iTerm2 session id and colours of the current tab, kept here since iTerm2's events start before the toolbelt server.
    final class TabFocus: @unchecked Sendable {
        private let lock = NSLock()
        private var id: String?
        var current: String? { lock.withLock { id } }
        func set(_ new: String?) {
            lock.withLock { id = new }
            Services.toolbelt?.focusChanged()
        }

        private var colors: ITermTheme?
        var theme: ITermTheme? { lock.withLock { colors } }
        func set(theme new: ITermTheme) {
            lock.withLock { colors = new }
            Services.toolbelt?.themeChanged()
        }
    }
    static let toolbeltFocus = TabFocus()

    static func startToolbelt(_ d: Daemon) {
        let t = ToolbeltServer(d)
        t.start()
        toolbelt = t
        d.server.onTablesChanged.append { t.changed($0) }
        d.server.register("toolbelt.url") { _ in
            ["url": .string(t.url), "identifier": .string("app.agentcompanion.toolbelt")]
        }
    }
}
