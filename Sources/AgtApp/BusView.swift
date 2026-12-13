import AgtCore
import GRDB
import SwiftUI

/// Bus threads (spec §8, UX document §4.6, P10): bus picker, connection state, thread list,
/// messages with their NATS sequence, Go to session, Mark as read, reply with scope.
struct BusThreadRow: Identifiable, Hashable {
    var id: String { "\(bus)|\(thread)" }
    var bus: String
    var thread: String
    var subject: String
    var remote: String
    var kind: String
    var claimedBy: String?
    var updatedAt: Int64
    var unread: Int
    var count: Int
    /// Messages waiting for this Mac's reply (`BusStore.awaitingSQL`).
    var awaiting = 0
    /// Date of the last message when the thread was closed without replying.
    var dismissedUpto: Int64?

    /// Label of the session on this machine that opened the thread, until the peer has replied to it.
    var openedBy: String? { BusThreads.ownTag(thread, remote: remote) }
}

struct BusMessageRow: Identifiable, Hashable {
    var id: String { "\(stream):\(seq)" }
    var stream: String
    var seq: Int64
    var sender: String
    var recipient: String
    var scope: String?
    var kind: String
    var ts: Int64
    var text: String
}

struct BusInfo: Hashable {
    var bus: String
    var local: Bool
    var enabled: Bool
    var status: String
    var detail: String?
    var url: String
    var identity: String
    var scripts: Bool
    /// Displayed name: the team for a space bus, the folder otherwise.
    var label: String
    /// Space team: encrypted, without the `~/.agent-bus` scripts.
    var space: Bool
}

extension AppModel {
    /// Moves a sent message out of its thread (`bus.detach`) and opens the thread it went to.
    func detachBusMessage(bus: String, _ m: BusMessageRow) {
        Task {
            guard let r = try? await client.call("bus.detach", ["bus": .string(bus), "stream": .string(m.stream), "seq": .int(m.seq)]),
                  let to = r["thread"]?.stringValue else { return }
            busThreadSelection = "\(bus)|\(to)"
        }
    }

    func refreshBus() {
        Task {
            guard let st = try? await client.call("bus.status") else { return }
            busInfos = (st["buses"]?.arrayValue ?? []).map { b in
                BusInfo(bus: b["bus"]?.stringValue ?? "?", local: b["local"]?.boolValue == true, enabled: b["enabled"]?.boolValue == true,
                        status: b["status"]?.stringValue ?? "arrete", detail: b["detail"]?.stringValue, url: b["url"]?.stringValue ?? "",
                        identity: b["identity"]?.stringValue ?? "", scripts: b["scripts"]?.boolValue != false,
                        label: b["label"]?.stringValue ?? b["bus"]?.stringValue ?? "?", space: b["space"] != nil)
            }
            busTeamHome = st["team_home"]?.stringValue ?? "~/.agent-bus"
            if let a = try? await client.call("bus.autoreply.status") {
                busAutoModes = (a["modes"]?.objectValue ?? [:]).compactMapValues { $0.stringValue.flatMap(BusAutoReply.Mode.init(rawValue:)) }
            }
            if busSelected == nil || !busInfos.contains(where: { $0.bus == busSelected && $0.enabled }) {
                busSelected = busInfos.first(where: \.enabled)?.bus
            }
        }
        reloadBusUnread()
        refreshTeam()
    }

    /// Auto-replies of a session. Direct mode first goes through a confirmation (RootView).
    func setAutoReply(_ s: SessionSummary, _ mode: BusAutoReply.Mode, confirmed: Bool = false) {
        if mode == .direct && !confirmed { confirmDirectReply = s; return }
        Task {
            if await act("bus.autoreply.set", ["id": .string(s.id), "mode": .string(mode.rawValue)]) != nil {
                busAutoModes[s.id] = mode == .off ? nil : mode
            }
        }
    }

    func reloadBusUnread() {
        guard let db = openDB() else { return }
        Task {
            let rows = (try? await db.read { db in
                try Row.fetchAll(db, sql: "SELECT bus_id, sum(unread) AS n FROM bus_threads GROUP BY bus_id HAVING n > 0")
            }) ?? []
            busUnreadByBus = Dictionary(rows.map { (($0["bus_id"] as String?) ?? "", ($0["n"] as Int?) ?? 0) }, uniquingKeysWith: +)
            let awaiting = (try? await db.read { db in
                try Row.fetchAll(db, sql: "SELECT bus_id, thread, updated_at FROM bus_threads WHERE awaiting > 0 ORDER BY updated_at")
            }) ?? []
            busAwaitingAll = awaiting.map { BusAwaitingThread(bus: $0["bus_id"] ?? "", thread: $0["thread"] ?? "", updatedAt: $0["updated_at"] ?? 0) }
        }
    }

    /// Go to a thread's session: resolved by the daemon, then opened as from the list (P1).
    /// When the session cannot be reached, or no session follows the thread, the alert offers a new session for it
    /// (`busStart`) rather than only the resume command (seen on 2026-12-13).
    func busGo(bus: String, thread: String) {
        let ref = BusThreadRef(bus: bus, thread: thread)
        Task {
            guard let r = await act("bus.resolve", ["bus": .string(bus), "thread": .string(thread)],
                                    onRefused: { self.openFailure = OpenFailure(session: nil, message: $0, thread: ref) }),
                  let sid = r["session"]?.stringValue else { return }
            await act("bus.read", ["bus": .string(bus), "thread": .string(thread)])
            if let s = session(sid) {
                await act("sessions.open", ["id": .string(s.id), "ask": true],
                          onRefused: { self.openFailure = OpenFailure(session: s, message: $0, thread: ref) })
            } else {
                await act("bus.go", ["bus": .string(bus), "thread": .string(thread), "ask": true],
                          onRefused: { self.openFailure = OpenFailure(session: nil, message: $0, thread: ref) })
            }
        }
    }

    /// New session for a thread: the user picks its folder (that of the session holding the thread, by default), then a
    /// tab starts with the thread's messages and takes the thread over (`bus.start`).
    func busStart(bus: String, thread: String, near holder: String? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = L(format: "Folder of the new session for thread #%@", thread)
        panel.prompt = L("Start the session")
        if let s = holder.flatMap({ session($0) }), let dir = s.cwd ?? s.project { panel.directoryURL = URL(fileURLWithPath: dir) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await act("bus.start", ["bus": .string(bus), "thread": .string(thread), "cwd": .string(url.path), "ask": true]) }
    }

    func showBusThread(bus: String, thread: String) {
        pane = .threads
        busSelected = bus
        busThreadSelection = "\(bus)|\(thread)"
        AppActivation.bringToFront()
    }
}

struct BusView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var threads: [BusThreadRow] = []
    @State private var confirmTeam: String?
    /// Topics a session holds and that wait for the user's decision (`agco bus topic --waiting`).
    @State private var waiting: [WaitingTopic] = []

    struct WaitingTopic: Identifiable, Equatable { var id: String { "\(session)/\(channel)" }; var session: String; var title: String; var channel: String; var note: String }

    var active: [BusInfo] { model.busInfos.filter(\.enabled) }
    var current: BusInfo? { active.first { $0.bus == model.busSelected } }

    var body: some View {
        VStack(spacing: 0) {
            if active.isEmpty {
                emptyState
            } else {
                header
                Rectangle().fill(theme.line).frame(height: 1)
                if !waiting.isEmpty { waitingBanner; Rectangle().fill(theme.line).frame(height: 1) }
                HSplitView {
                    threadList.frame(minWidth: 320, idealWidth: 420)
                    Group {
                        if let sel = model.busThreadSelection, let t = threads.first(where: { $0.id == sel }) {
                            BusThreadDetail(thread: t, info: current)
                        } else {
                            // Same empty state as a session sheet: a symbol, what is missing, how to get it.
                            if threads.isEmpty {
                                EmptyState(symbol: "bubble.left.and.bubble.right", title: "No thread yet",
                                           message: "Requests and replies exchanged on this bus will appear here.") { EmptyView() }
                            } else {
                                EmptyState(symbol: "bubble.left.and.text.bubble.right", title: "No thread selected",
                                           message: "Choose a thread in the list to read its messages and reply.") { EmptyView() }
                            }
                        }
                    }
                    .frame(minWidth: 380, maxWidth: .infinity)
                }
            }
        }
        .onAppear { model.refreshBus(); load() }
        .onChange(of: model.lastDataAt) { _, _ in load() }
        .onChange(of: model.busSelected) { _, _ in load() }
        .confirmationDialog("Read the “\(confirmTeam ?? "")” bus?", isPresented: Binding(get: { confirmTeam != nil }, set: { if !$0 { confirmTeam = nil } }),
                            titleVisibility: .visible) {
            Button("Read this bus") {
                if let b = confirmTeam { Task { await model.act("bus.enable", ["bus": .string(b), "enabled": true]); model.refreshBus() } }
                confirmTeam = nil
            }
            Button("Cancel", role: .cancel) { confirmTeam = nil }
        } message: {
            Text("The daemon follows the stream with its own ephemeral consumer, never the team's, and only keeps what is addressed to you, what you send and broadcasts. Sending goes through agent-bus-say.sh.")
        }
    }

    /// Decisions the sessions wait for: what they hold, so that nobody takes them for work to do.
    var waitingBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Waiting for your decision", systemImage: "hourglass").font(Typo.secondary).foregroundStyle(theme.text)
            ForEach(waiting) { w in
                Text("\(w.channel) · \(w.title.isEmpty ? String(w.session.prefix(8)) : w.title)" + (w.note.isEmpty ? "" : " · \(w.note)"))
                    .font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(2).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    // MARK: Empty state (UX document §5)

    /// Team bus: mentioned only if one exists.
    var showTeam: Bool { !model.busInfos.filter { !$0.local }.isEmpty }

    var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 34)).foregroundStyle(theme.muted).accessibilityHidden(true)
            Text("No bus read").font(Typo.viewTitle)
            Text(showTeam ? "Bus threads show the messages between sessions. Start a local bus on this Mac, or read a team bus declared in \(model.busTeamHome)."
                          : "Bus threads show the messages your sessions send each other. Start a local bus on this Mac so they can talk.")
                .multilineTextAlignment(.center).foregroundStyle(theme.muted).frame(maxWidth: 460)
            HStack {
                Button("Start a local bus") {
                    Task { await model.act("bus.enable", ["bus": "local", "enabled": true]); try? await Task.sleep(for: .seconds(1)); model.refreshBus() }
                }
                .disabled(!model.daemonConnected)
                ForEach(model.busInfos.filter { !$0.local && !$0.space }, id: \.bus) { b in
                    Button("Read ~/.agent-bus (\(b.bus))") { confirmTeam = b.bus }.disabled(!model.daemonConnected)
                }
                ForEach(model.busInfos.filter(\.space), id: \.bus) { b in
                    Button("Read “\(b.label)”") {
                        Task { await model.act("bus.enable", ["bus": .string(b.bus), "enabled": true]); model.refreshBus() }
                    }
                    .disabled(!model.daemonConnected)
                }
            }
            if showTeam && model.busInfos.filter({ !$0.local }).isEmpty {
                Text("No team bus found in \(model.busTeamHome)/buses.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Header

    var header: some View {
        HStack(spacing: 10) {
            Picker("Bus", selection: Binding(get: { model.busSelected ?? "" }, set: { model.busSelected = $0; model.busThreadSelection = nil })) {
                ForEach(active, id: \.bus) { b in
                    let name = b.local ? "\(b.bus) (local)" : b.label
                    let n = model.busUnreadByBus[b.bus] ?? 0
                    // The count per bus says where the badge's unread messages are when the bus shown has none.
                    Text(n > 0 ? L(format: "%@ · %lld unread", name, n) : name).tag(b.bus)
                }
            }
            .frame(width: 200)
            if let c = current {
                let ok = c.status == "connecte"
                let alert = c.status == "injoignable" || c.status == "relay_lost" || c.status == "team_not_on_node"
                Image(systemName: ok ? "checkmark.circle.fill" : (alert ? "exclamationmark.triangle.fill" : "pause.circle"))
                    .foregroundStyle(ok ? theme.ok : theme.warn).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(ok ? (c.space ? "Connected, encrypted · \(c.identity)" : "Connected · \(c.identity)")
                         : c.status == "relay_lost" ? "Relay lost: colleagues cannot reach this Mac"
                         : c.status == "team_not_on_node" ? "Sending impossible for now: the peer-to-peer node does not know this team"
                         : c.status != "injoignable" ? "Connecting…"
                         : c.space ? "Space unreachable or team registry unreadable" : "NATS unreachable: messages reread from inbox.log and sent.log")
                        .font(Typo.secondary).foregroundStyle(theme.text)
                    Text(c.detail.map { "\(c.url) · \($0)" } ?? c.url).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            Spacer()
            // Every bus being read, like the badge: the unread messages may be on a bus other than the one shown.
            Button("Mark all as read") {
                let buses = active.map(\.bus).filter { (model.busUnreadByBus[$0] ?? 0) > 0 }
                Task {
                    for b in buses { await model.act("bus.read", ["bus": .string(b)]) }
                    model.reloadBusUnread()
                }
            }
            .help("Marks the threads of every bus you read as read, not only the one shown.")
            .disabled(model.busUnread == 0)
            Menu {
                ForEach(model.busInfos, id: \.bus) { b in
                    Button(b.enabled ? "Stop reading “\(b.label)”" : "Read “\(b.label)”") {
                        if !b.enabled && !b.local && !b.space { confirmTeam = b.bus; return }
                        Task { await model.act("bus.enable", ["bus": .string(b.bus), "enabled": .bool(!b.enabled)]); model.refreshBus() }
                    }
                }
                if !model.busInfos.contains(where: \.local) {
                    Button("Start a local bus") { Task { await model.act("bus.enable", ["bus": "local", "enabled": true]); model.refreshBus() } }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).frame(width: 30)
            .accessibilityLabel("Buses read")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    // MARK: Thread list

    var threadList: some View {
        List(selection: $model.busThreadSelection) {
            ForEach(threads) { t in
                BusThreadCell(t: t).tag(t.id)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .onChange(of: model.busThreadSelection) { _, sel in
            if let sel, let t = threads.first(where: { $0.id == sel }), t.unread > 0 {
                Task { await model.act("bus.read", ["bus": .string(t.bus), "thread": .string(t.thread)]) }
            }
        }
    }

    func load() {
        guard let db = model.openDB(), let bus = model.busSelected else { threads = []; return }
        Task {
            let found: [WaitingTopic] = (try? await db.read { db -> [WaitingTopic] in
                guard let raw = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [BusChannels.settingKey]),
                      let tuned = try? JSONDecoder().decode(BusChannels.self, from: Data(raw.utf8)) else { return [] }
                let now = nowMs()
                var out: [WaitingTopic] = []
                for (sid, e) in tuned.sessions.sorted(by: { $0.key < $1.key }) where now - e.updated < BusChannels.ttl {
                    for (c, t) in (e.topics ?? [:]).sorted(by: { $0.key < $1.key }) where t.state == .waiting && e.channels.contains(c) {
                        let title = try String.fetchOne(db, sql: "SELECT coalesce(cc_custom_title, cc_ai_title, '') FROM sessions WHERE id=?",
                                                        arguments: [sid]) ?? ""
                        out.append(WaitingTopic(session: sid, title: title, channel: c, note: t.note ?? ""))
                    }
                }
                return out
            }) ?? []
            if found != waiting { waiting = found }
        }
        Task {
            let rows: [Row] = (try? await db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT bus_id, thread, subject, remote, kind, claimed_by, updated_at, unread, awaiting, dismissed_upto,
                      (SELECT count(*) FROM bus_messages m WHERE m.bus_id=t.bus_id AND m.thread=t.thread) AS n
                    FROM bus_threads t WHERE bus_id=? ORDER BY updated_at DESC LIMIT 500
                    """, arguments: [bus])
            }) ?? []
            threads = rows.map { r in
                BusThreadRow(bus: r["bus_id"], thread: r["thread"], subject: r["subject"] ?? "", remote: r["remote"] ?? "", kind: r["kind"] ?? "",
                             claimedBy: r["claimed_by"], updatedAt: r["updated_at"] ?? 0, unread: r["unread"] ?? 0, count: r["n"] ?? 0,
                             awaiting: r["awaiting"] ?? 0, dismissedUpto: r["dismissed_upto"])
            }
            model.reloadBusUnread()
        }
    }
}

struct BusThreadCell: View {
    @Environment(\.theme) private var theme
    let t: BusThreadRow

    var kindSymbol: String {
        switch t.kind {
        case "fichier": return "doc"
        case "info": return "megaphone"
        default: return t.claimedBy != nil ? "person.crop.circle.badge.checkmark" : "questionmark.bubble"
        }
    }
    var kindLabel: String {
        switch t.kind {
        case "fichier": return L("file")
        case "info": return L("info")
        default: return t.claimedBy != nil ? L("claimed request") : L("request")
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: t.unread > 0 ? "circle.fill" : "circle").font(.system(size: 7)).padding(.top, 5)
                .foregroundStyle(t.unread > 0 ? theme.accent : .clear).accessibilityHidden(true)
            Image(systemName: kindSymbol).foregroundStyle(theme.muted).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(t.remote).font(Typo.body.weight(t.unread > 0 ? .bold : .regular)).foregroundStyle(theme.text)
                    if let tag = t.openedBy {
                        Text("#\(tag) · no reply").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    } else {
                        Text("#\(t.thread)").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    }
                    Spacer()
                    // Relative times ("just now", "12 min ago") are redrawn every minute: drawn once, a thread kept
                    // saying "just now" long after its last message.
                    TimelineView(.everyMinute) { _ in
                        Text(Format.ago(t.updatedAt)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                    }
                }
                Text(t.subject).font(Typo.secondary.weight(t.unread > 0 ? .semibold : .regular)).foregroundStyle(theme.text).lineLimit(2)
                HStack(spacing: 6) {
                    Text(L(format: "%@ · %lld message%@", kindLabel, t.count, t.count > 1 ? "s" : "") + (t.unread == 1 ? L(" · 1 unread") : t.unread > 1 ? L(format: " · %lld unread", t.unread) : ""))
                        .foregroundStyle(theme.muted)
                    // Same mark as the menu bar bubble: it stays once the thread is read, until a reply.
                    if t.awaiting > 0 {
                        Label("Waiting for your reply", systemImage: "bubble.left.fill").foregroundStyle(theme.accent)
                    }
                }
                .font(Typo.secondary)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(t.awaiting > 0 ? L("waiting for your reply, ") : "")\(t.unread > 0 ? L("unread, ") : "")\(kindLabel), \(t.remote), \(t.subject)")
    }
}

struct BusThreadDetail: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let thread: BusThreadRow
    let info: BusInfo?
    @State private var messages: [BusMessageRow] = []
    @State private var reply = ""
    @State private var scope = ""
    @State private var sending = false
    @State private var drafting = false
    @State private var outcome: (ok: Bool, text: String)?
    /// Draft written automatically when the last message arrives (`BusAutoReply`, draft mode).
    @State private var autoDraft: AutoDraft?
    @State private var autoRunning = false

    struct AutoDraft: Equatable { var id: Int64; var text: String; var session: String; var cost: Double? }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(thread.subject).font(Typo.viewTitle).foregroundStyle(theme.text).lineLimit(2).textSelection(.enabled)
                    if let tag = thread.openedBy {
                        Text("Written by your session \(tag) to \(thread.remote) · no reply yet")
                            .font(Typo.secondary).foregroundStyle(theme.muted)
                    } else {
                        Text(L(format: "Thread #%@ · with %@", thread.thread, thread.remote) + (thread.claimedBy.map { id in L(format: " · claimed by %@", holderName(id)) } ?? ""))
                            .font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                    replyState
                }
                Spacer()
                Menu("Give to…") {
                    Button("New session…") { model.busStart(bus: thread.bus, thread: thread.thread, near: thread.claimedBy) }
                    Divider()
                    ForEach(model.sessions.filter { $0.pid != nil && $0.id != thread.claimedBy }.prefix(30)) { s in
                        Button(s.title.isEmpty ? String(s.id.prefix(8)) : s.title) {
                            Task { await model.act("bus.hand", ["bus": .string(thread.bus), "thread": .string(thread.thread),
                                                                "session": .string(s.id)]) }
                        }
                    }
                }
                .help("The session you pick follows the thread from now on and receives its messages still waiting for an answer. New session: started in the folder you choose, with the thread's messages.")
                .disabled(!model.daemonConnected)
                .fixedSize()
                Button("Go to session") { model.busGo(bus: thread.bus, thread: thread.thread) }
                    .disabled(!model.daemonConnected)
                Button("Mark as read") { Task { await model.act("bus.read", ["bus": .string(thread.bus), "thread": .string(thread.thread)]) } }
                    .disabled(thread.unread == 0)
                if thread.awaiting > 0 {
                    Button("Close without replying") { dismiss(upto: .none) }
                        .help("No reply needed: the bubble in the menu bar stops reminding you of this thread until a new message comes.")
                        .disabled(!model.daemonConnected)
                }
            }
            .padding(12)
            Rectangle().fill(theme.line).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(messages) { m in BusMessageCard(m: m, me: info?.identity ?? "", bus: thread.bus).id(m.id) }
                    }
                    .padding(12)
                }
                .onChange(of: messages) { _, ms in if let l = ms.last { proxy.scrollTo(l.id, anchor: .bottom) } }
            }
            Rectangle().fill(theme.line).frame(height: 1)
            if autoRunning || autoDraft != nil { autoBanner }
            composer
        }
        .onAppear(perform: load)
        .onChange(of: thread) { _, _ in load() }
        .onChange(of: model.lastDataAt) { _, _ in load() }
    }

    /// Whether the thread waits for a reply, or was closed without one (with a way back).
    @ViewBuilder var replyState: some View {
        if thread.awaiting > 0 {
            Label("Waiting for your reply", systemImage: "bubble.left.fill").font(Typo.secondary).foregroundStyle(theme.accent)
        } else if let upto = thread.dismissedUpto, upto > lastOwnMessage {
            HStack(spacing: 6) {
                Text("Closed without replying").foregroundStyle(theme.muted)
                Button("Reopen") { dismiss(upto: .some(nil)) }.buttonStyle(.link).disabled(!model.daemonConnected)
            }
            .font(Typo.secondary)
        }
    }

    /// Date of this Mac's last message in the thread (0: none).
    var lastOwnMessage: Int64 {
        let me = info?.identity ?? ""
        return messages.last { $0.sender == me || $0.sender.hasPrefix("\(me)@") || $0.sender.hasPrefix("\(me)#") }?.ts ?? 0
    }

    /// "Close without replying" (`upto` absent), or "Reopen" (`upto` nil).
    func dismiss(upto: Int64??) {
        var p: [String: JSONValue] = ["bus": .string(thread.bus), "thread": .string(thread.thread)]
        if let upto { p["upto"] = upto.map { .int($0) } ?? .null }
        Task { await model.act("bus.dismiss", p) }
    }

    /// Title of the session that holds the thread, its identifier when it is not in the list.
    func holderName(_ id: String) -> String {
        guard let s = model.sessions.first(where: { $0.id == id }), !s.title.isEmpty else { return String(id.prefix(8)) }
        return "\(s.title) (\(id.prefix(8)))"
    }

    var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Reply to \(thread.remote)").font(Typo.secondary).foregroundStyle(theme.muted)
                Spacer()
                TextField("Scope", text: $scope, prompt: Text("scope (slug, optional)")).frame(width: 190)
                    .accessibilityLabel("Reply scope")
            }
            TextEditor(text: $reply).font(Typo.body).frame(minHeight: 60, maxHeight: 120)
                .scrollContentBackground(.hidden).background(theme.panel)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.line))
                .accessibilityLabel("Reply text")
            HStack {
                if let o = outcome {
                    Image(systemName: o.ok ? "checkmark.circle" : "xmark.octagon").foregroundStyle(o.ok ? theme.ok : theme.bad).accessibilityHidden(true)
                    Text(o.text).font(Typo.monoSmall).foregroundStyle(o.ok ? theme.muted : theme.bad).textSelection(.enabled).lineLimit(6)
                }
                Spacer()
                Text("\(reply.count) / 4000").font(Typo.monoSmall).foregroundStyle(reply.count > 4000 ? theme.bad : theme.muted)
                Button(drafting ? "Drafting…" : "Draft by the session") { draft() }
                    .help("The session attached to the thread drafts a reply from its context, without being woken up. Nothing is sent: you review, then send.")
                    .disabled(drafting || sending || !model.daemonConnected)
                Button(sending ? "Sending…" : "Send") { send() }
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(sending || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.daemonConnected)
            }
            if info?.scripts == false && info?.local == false {
                Text("agent-bus-say.sh not found: cannot send on this bus.").font(Typo.secondary).foregroundStyle(theme.bad)
            }
        }
        .padding(12)
    }

    var autoBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: autoRunning ? "ellipsis.bubble" : "text.bubble").foregroundStyle(theme.accent).accessibilityHidden(true)
            if let a = autoDraft, !autoRunning {
                let cost = TaskLabels.cost(a.cost).map { " · " + L(format: "%@ at API prices", $0) } ?? ""
                Text("Automatic draft from “\(model.session(a.session)?.title ?? String(a.session.prefix(8)))”\(cost)").font(Typo.secondary).foregroundStyle(theme.text)
                Spacer()
                Button("Use") {
                    reply = a.text
                    outcome = (true, L("Automatic draft picked up: review it before sending."))
                    mark(a.id, BusAutoReply.Status.used)
                }
                .help("Puts the draft in the reply box, replacing the current text. Nothing is sent.")
                Button("Dismiss") { mark(a.id, BusAutoReply.Status.dismissed) }
            } else {
                Text("The thread's session is drafting a reply…").font(Typo.secondary).foregroundStyle(theme.muted)
                Spacer()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(theme.panel)
        .accessibilityElement(children: .contain)
    }

    func mark(_ id: Int64, _ status: String) {
        autoDraft = nil
        Task { await model.act("bus.autoreply.mark", ["id": .int(id), "status": .string(status)]) }
    }

    /// Draft written by the thread's session (`bus.draft`): it replaces the current text, nothing is sent.
    func draft() {
        drafting = true
        outcome = nil
        Task {
            let r = await model.act("bus.draft", ["bus": .string(thread.bus), "thread": .string(thread.thread)],
                                    onRefused: { msg in outcome = (false, msg) })
            drafting = false
            guard let r, let text = r["draft"]?.stringValue else { return }
            reply = text
            let cost = TaskLabels.cost(r["cost_usd"]?.doubleValue).map { " · " + L(format: "%@ at API prices", $0) } ?? ""
            outcome = (true, L(format: "Draft from session %@%@: review it before sending.", String((r["session"]?.stringValue ?? "?").prefix(8)), cost))
        }
    }

    func send() {
        sending = true
        outcome = nil
        var p: [String: JSONValue] = ["bus": .string(thread.bus), "to": .string(thread.remote), "text": .string(reply), "thread": .string(thread.thread)]
        if !scope.isEmpty { p["scope"] = .string(scope) }
        Task {
            // The script's refusal is shown as is, under the field: the text stays in place to be fixed.
            let r = await model.act("bus.send", p, onRefused: { msg in outcome = (false, msg) })
            sending = false
            if let r {
                outcome = (true, r["output"]?.stringValue ?? L("sent"))
                reply = ""
            }
        }
    }

    func load() {
        guard let db = model.openDB() else { return }
        let t = thread
        Task {
            let rows: [Row] = (try? await db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT stream, seq, sender, recipient, scope, kind, ts, text FROM bus_messages
                    WHERE bus_id=? AND thread=? ORDER BY ts, seq
                    """, arguments: [t.bus, t.thread])
            }) ?? []
            messages = rows.map { r in
                BusMessageRow(stream: r["stream"], seq: r["seq"], sender: r["sender"] ?? "", recipient: r["recipient"] ?? "", scope: r["scope"],
                              kind: r["kind"] ?? "", ts: r["ts"] ?? 0, text: r["text"] ?? "")
            }
            // Table missing until the daemon has migrated: no banner.
            let auto = try? await db.read { db -> (AutoDraft?, Bool) in
                let d = try BusAutoReply.pendingDraft(db, bus: t.bus, thread: t.thread)
                let running = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM bus_autoreplies WHERE bus_id=? AND thread=? AND status=?)",
                                                arguments: [t.bus, t.thread, BusAutoReply.Status.running]) ?? false
                return (d.map { AutoDraft(id: $0.id, text: $0.text, session: $0.session, cost: $0.cost) }, running)
            }
            autoDraft = auto?.0
            autoRunning = auto?.1 ?? false
        }
    }
}

struct BusMessageCard: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let m: BusMessageRow
    let me: String
    var bus = ""

    var mine: Bool { m.sender == me || m.sender.hasPrefix("\(me)@") || m.sender.hasPrefix("\(me)#") }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: mine ? "arrow.up.right" : "arrow.down.left").foregroundStyle(theme.muted).accessibilityHidden(true)
                    Text(m.sender).font(Typo.mono).foregroundStyle(theme.text)
                    Text("→ \(m.recipient)").font(Typo.mono).foregroundStyle(theme.muted)
                    if let s = m.scope { Text("[\(s)]").font(Typo.monoSmall).foregroundStyle(theme.muted) }
                    Spacer()
                    Text(m.stream.hasSuffix(".log") ? "\(m.stream):\(m.seq)" : "seq \(m.seq)").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    TimelineView(.everyMinute) { _ in
                        Text(Format.ago(m.ts)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                    }
                }
                Text(m.text).font(Typo.body).foregroundStyle(theme.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(mine ? L("sent") : L("received")), from \(m.sender) to \(m.recipient), sequence \(m.seq): \(m.text)")
            // Announced transfer (session or file): picked up from here.
            if !mine, let ref = SendRef.from(bus: bus, text: m.text) {
                Button(ref.session ? "Resume the session…" : "Save the file…") { model.receiveTarget = ref }
                    .themedButton().disabled(!model.daemonConnected)
            }
            // Invitation to a colleague's room: handled in Rooms.
            if !mine, bus.hasPrefix("espace-"), RoomRemote.parse(m.text)?.marker.verb == .invitation {
                Button("See the invitation in Rooms") { model.pane = .rooms }.themedButton()
            }
        }
        .padding(10)
        .contextMenu {
            // A message from my side filed in another conversation: moved out by hand.
            if mine, m.recipient != "all" {
                Button("Move to a new thread") { model.detachBusMessage(bus: bus, m) }.disabled(!model.daemonConnected)
            }
        }
        // In dark mode, no border: a received message on `panel`, mine one step above, so neither looks recessed.
        .background(RoundedRectangle(cornerRadius: 8).fill(theme.isDark ? (mine ? theme.raise : theme.panel)
                                                                        : (mine ? theme.panel : theme.side)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.cardLine))
    }
}
