import AgtCore
import SwiftUI

/// Rooms: discussions between open sessions, led by a host session (`Rooms`). Opened from
/// the session list (select 2 to 6 open sessions, "Ouvrir une salle…"), thread reread from the
/// host's transcript, cost at API pricing.

/// Sessions chosen for a room: presented as a sheet by the root view.
struct RoomCandidates: Identifiable {
    let id = UUID()
    var sessions: [SessionSummary]
}

struct RoomThread {
    var room: Room
    var messages: [RoomMessage]
    var costs: [String: Double]
    /// Invitations sent to teammates (`RoomRemote`), by identity.
    var invites: [String: RoomInviteInfo] = [:]
}

/// A teammate's invitation, as seen by the host.
struct RoomInviteInfo: Hashable {
    var handle: String
    var status: RoomRemote.Status
    var sessionTitle: String?
}

/// Space team and its members (self excluded), to invite into a room.
struct ColleagueTeam: Hashable {
    var bus: String
    var name: String
    var members: [String]

    static func parse(_ v: JSONValue?) -> [ColleagueTeam] {
        (v?.arrayValue ?? []).compactMap { t in
            guard let bus = t["bus"]?.stringValue else { return nil }
            return ColleagueTeam(bus: bus, name: t["name"]?.stringValue ?? bus, members: (t["members"]?.arrayValue ?? []).compactMap(\.stringValue))
        }.filter { !$0.members.isEmpty }
    }
}

/// Invitation received into a teammate's room (guest side).
struct RoomGuestInfo: Identifiable, Hashable {
    var id: String
    var owner: String
    var subject: String
    var team: String?
    var status: RoomRemote.Status
    var sessionTitle: String?
    var spentUSD: Double
    var maxUSD: Double?
    var questions: Int
    var createdAt: Int64
    var answeredAt: Int64?

    static func parse(_ v: JSONValue) -> RoomGuestInfo? {
        guard let id = v["id"]?.stringValue, let st = v["status"]?.stringValue.flatMap(RoomRemote.Status.init(rawValue:)) else { return nil }
        return RoomGuestInfo(id: id, owner: v["from"]?.stringValue ?? "?", subject: v["subject"]?.stringValue ?? "", team: v["team"]?.stringValue,
                             status: st, sessionTitle: v["session_title"]?.stringValue, spentUSD: v["spent_usd"]?.doubleValue ?? 0,
                             maxUSD: v["max_usd"]?.doubleValue, questions: Int(v["questions"]?.intValue ?? 0),
                             createdAt: v["at"]?.intValue ?? 0, answeredAt: v["last_question_at"]?.intValue)
    }

    /// Still worth showing: pending, accepted, or closed less than a day ago.
    var shown: Bool {
        status == .pending || status == .accepted || nowMs() - max(createdAt, answeredAt ?? 0) < 86_400_000
    }
}

extension AppModel {
    func proposeRoom(_ l: [SessionSummary]) {
        // Sleeping or stopped sessions stay asleep: the host queries them with `agco ask`.
        roomCandidates = RoomCandidates(sessions: l.filter { $0.state.isLive || ($0.state.isResumable && $0.state != .archived) })
    }

    func loadRooms() async -> [Room] {
        guard daemonConnected, let r = try? await client.call("rooms.list") else { return [] }
        return (r.arrayValue ?? []).compactMap { try? $0.decode(Room.self) }
    }

    func loadRoomThread(_ id: String) async -> RoomThread? {
        guard daemonConnected else { return nil }
        let r: JSONValue
        do { r = try await client.call("rooms.thread", ["id": .string(id)]) } catch {
            AgtLog.shared.info("rooms.thread \(id.prefix(8)) : \(error)"); return nil
        }
        guard let room = try? r["room"]?.decode(Room.self) else { AgtLog.shared.info("rooms.thread : salle illisible"); return nil }
        let msgs = (try? r["messages"]?.decode([RoomMessage].self)) ?? []
        var costs: [String: Double] = [:]
        if case .object(let o)? = r["cost_usd"] {
            for (k, v) in o { if case .double(let d) = v { costs[k] = d } else if let i = v.intValue { costs[k] = Double(i) } }
        }
        var invites: [String: RoomInviteInfo] = [:]
        for i in r["invitations"]?.arrayValue ?? [] {
            guard let a = i["to"]?.stringValue, let st = i["status"]?.stringValue.flatMap(RoomRemote.Status.init(rawValue:)) else { continue }
            invites[a] = RoomInviteInfo(handle: a, status: st, sessionTitle: i["session"]?.stringValue)
        }
        return RoomThread(room: room, messages: msgs, costs: costs, invites: invites)
    }

    func loadColleagueTeams() async -> [ColleagueTeam] {
        guard daemonConnected, let r = try? await client.call("rooms.colleagues") else { return [] }
        return ColleagueTeam.parse(r)
    }

    func loadRoomGuests() async -> [RoomGuestInfo] {
        guard daemonConnected, let r = try? await client.call("rooms.invitations") else { return [] }
        return (r.arrayValue ?? []).compactMap(RoomGuestInfo.parse)
    }
}

// MARK: Ouverture

struct RoomSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    let candidates: RoomCandidates
    /// Space teams, given up front (previews); otherwise read from the daemon.
    var initialTeams: [ColleagueTeam]?

    @State private var teams: [ColleagueTeam] = []
    @State private var invited: [RoomRemote.Colleague] = []
    @State private var subject = ""
    @State private var rounds = 3
    @State private var budget: Double?
    /// Limits the user can raise: number of turns, spending cap.
    @State private var limitRounds = true
    @State private var capBudget = true
    @State private var prompt: String?
    @State private var error: String?
    @State private var busy = false
    /// Folder the host opens in; nil: the first participant's (the daemon's choice).
    @State private var animatorDir: String?
    /// Profiles of the open participants when there are several (from `rooms.draft`), and the one the host runs under.
    @State private var hostProfiles: [(dir: String, label: String)] = []
    @State private var hostProfile: String?

    /// Participants' folders, without duplicates, in selection order.
    var sessionDirs: [String] {
        candidates.sessions.compactMap(\.cwd).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }
    var cwdParam: JSONValue { animatorDir.map { .string($0) } ?? .null }

    var ids: [JSONValue] { candidates.sessions.map { .string($0.id) } }
    var total: Int { candidates.sessions.count + invited.count }
    var tooFew: Bool { candidates.sessions.isEmpty || total < 2 }
    /// Chosen budget, otherwise the one suggested by the number of sessions and turns.
    var maxUSD: Double { budget ?? Rooms.suggestedBudget(participants: total, rounds: rounds) }
    var roundsParam: JSONValue { .int(Int64(limitRounds ? rounds : Rooms.unlimitedRounds)) }
    var budgetParam: JSONValue { capBudget ? .double(maxUSD) : .null }
    var colleaguesParam: JSONValue { .array(invited.map { ["bus": .string($0.bus), "to": .string($0.handle)] }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Open a room").font(Typo.viewTitle)
            Text("A host session opens in a new tab. It writes to the open sessions with Claude Code's messaging and asks the sleeping ones without waking them, compares the answers, then gives you a summary.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                Text("Participants").font(Typo.section).foregroundStyle(theme.muted)
                ForEach(candidates.sessions, id: \.id) { s in
                    HStack(spacing: 6) {
                        Label(s.title, systemImage: "circle.fill").labelStyle(RoomDotLabel(live: s.state.isLive)).font(Typo.body).lineLimit(1)
                        if !s.state.isLive { Text("answers without being woken").font(Typo.secondary).foregroundStyle(theme.muted) }
                    }
                }
                ForEach(invited, id: \.self) { c in
                    HStack(spacing: 6) {
                        Label(c.handle, systemImage: "person.crop.circle").font(Typo.body).lineLimit(1)
                        Text("a colleague's session, chosen by them when they accept").font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                }
                if tooFew {
                    Text(teams.isEmpty ? "Choose at least two sessions in the list (⌘-click), then “Open a room…”."
                                       : "Choose at least one of your sessions, and another session or a colleague.")
                        .font(Typo.secondary).foregroundStyle(theme.warn)
                }
            }

            if prompt == nil, !teams.isEmpty { colleaguesPicker }

            if prompt == nil {
                TextField("Discussion topic", text: $subject).textFieldStyle(.roundedBorder)
                    .onSubmit { draft() }
                HStack {
                    Toggle("Limit the rounds", isOn: $limitRounds).toggleStyle(.checkbox)
                    if limitRounds {
                        Stepper(value: $rounds, in: Rooms.roundsRange) { Text("at most \(rounds) round\(rounds > 1 ? "s" : "")") }
                    } else {
                        Text("the host wraps up once positions have converged").font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                }
                HStack {
                    Toggle("Spending cap", isOn: $capBudget).toggleStyle(.checkbox)
                    if capBudget {
                        Stepper(value: Binding(get: { maxUSD }, set: { budget = $0 }), in: 0.5...20, step: 0.5) {
                            Text("Budget: \(TaskLabels.cost(maxUSD) ?? "") at API prices")
                        }
                    }
                }
                Text(capBudget
                     ? "Count about $0.40 per session on the first round, host included: each participant rereads its whole context. The app warns you at 80% of the budget and stops the room when it is reached: the host is put to sleep, with no summary."
                     : "Expect about $0.40 per session on the first round, host included: each participant rereads its whole context. Without a cap, the room runs until the summary or until you stop it; the cost stays visible in Rooms.")
                    .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                animatorDirPicker
            } else {
                if hostProfiles.count > 1 { hostProfilePicker }
                Text("Host's instructions: review them, you can edit them. A participant acts on what it is asked, within its permissions.")
                    .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                TextEditor(text: Binding(get: { prompt ?? "" }, set: { prompt = $0 }))
                    .font(Typo.mono).frame(minHeight: 220)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.line))
            }

            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true) }

            HStack {
                if prompt != nil { Button("Back") { prompt = nil } }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if prompt == nil {
                    Button("Prepare the instructions") { draft() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || tooFew || subject.trimmingCharacters(in: .whitespaces).isEmpty)
                } else {
                    Button("Open the room") { open() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .task {
            if let initialTeams { teams = initialTeams; return }
            teams = await model.loadColleagueTeams()
        }
    }

    /// Host folder: a participant's, or another one picked in the Finder.
    var animatorDirPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Picker("Host folder", selection: Binding(get: { animatorDir ?? sessionDirs.first ?? "" },
                                                                     set: { animatorDir = $0 })) {
                    ForEach(sessionDirs, id: \.self) { Text(verbatim: Format.path($0)).tag($0) }
                    if let d = animatorDir, !sessionDirs.contains(d) { Text(verbatim: Format.path(d)).tag(d) }
                    if sessionDirs.isEmpty, animatorDir == nil { Text(verbatim: "~").tag("") }
                }
                Button("Other…") { chooseAnimatorDir() }
            }
            Text("The host opens in this folder and loads its instructions (CLAUDE.md, skills, settings).")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Claude Code messaging only links sessions of one account: the host's profile decides which open sessions it
    /// talks to live; the others answer without being woken. Changing it prepares the instructions again.
    var hostProfilePicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Host profile", selection: Binding(get: { hostProfile ?? hostProfiles.first?.dir ?? "" },
                                                      set: { hostProfile = $0; draft() })) {
                ForEach(hostProfiles, id: \.dir) { Text(verbatim: $0.label).tag($0.dir) }
            }
            .disabled(busy)
            Text("Your sessions come from several profiles. The host writes live to the open sessions of its profile; the others answer without being woken, and nothing of the exchange shows in their tab. The host's cost goes to this profile's account.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    func chooseAnimatorDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if let d = animatorDir ?? sessionDirs.first { panel.directoryURL = URL(fileURLWithPath: d) }
        if panel.runModal() == .OK, let url = panel.url { animatorDir = url.path }
    }

    /// Space teammates to invite: each will pick their session when accepting.
    var colleaguesPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Invite colleagues").font(Typo.section).foregroundStyle(theme.muted)
            ForEach(teams, id: \.bus) { t in
                ForEach(t.members, id: \.self) { m in
                    let c = RoomRemote.Colleague(bus: t.bus, handle: m)
                    Toggle(isOn: Binding(get: { invited.contains(c) }, set: { on in
                        if on { if !invited.contains(c) { invited.append(c) } } else { invited.removeAll { $0 == c } }
                        prompt = nil
                    })) {
                        Text(teams.count > 1 ? "\(m) · \(t.name)" : m).font(Typo.body)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!invited.contains(c) && total >= Rooms.maxParticipants)
                }
            }
            Text("Your colleague accepts in their app and chooses their session: it answers from their Mac, without tools and under their account, and what it costs stays with them. Exchanges go through the space, encrypted.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    func draft() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            let params: [String: JSONValue] = ["ids": .array(ids), "subject": .string(subject), "rounds": roundsParam,
                                               "max_usd": budgetParam, "colleagues": colleaguesParam, "cwd": cwdParam,
                                               "host_profile": hostProfile.map { .string($0) } ?? .null]
            let r = await model.act("rooms.draft", params, onRefused: { error = $0 })
            if let p = r?["prompt"]?.stringValue { prompt = p }
            if let r {
                hostProfiles = (r["profiles"]?.arrayValue ?? []).compactMap { v in
                    v["config_dir"]?.stringValue.map { (dir: $0, label: v["label"]?.stringValue ?? $0) }
                }
                if hostProfile == nil, let dir = r["room"]?["configDir"]?.stringValue ?? r["room"]?["config_dir"]?.stringValue {
                    hostProfile = dir
                }
            }
        }
    }

    func open() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            let r = await model.act("rooms.open", ["ids": .array(ids), "subject": .string(subject), "rounds": roundsParam,
                                                   "max_usd": budgetParam, "prompt": .string(prompt ?? ""), "ask": true,
                                                   "colleagues": colleaguesParam, "cwd": cwdParam,
                                                   "host_profile": hostProfile.map { .string($0) } ?? .null],
                                    onRefused: { error = $0 })
            guard let r, let room = try? r["room"]?.decode(Room.self) else { return }
            AppModel.bringTerminalForward(r["terminal_bundle"]?.stringValue)
            model.roomSelection = room.id
            model.pane = .rooms
            dismiss()
        }
    }
}

struct RoomDotLabel: LabelStyle {
    @Environment(\.theme) private var theme
    var live = true
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 6)).foregroundStyle(live ? theme.ok : theme.muted).accessibilityHidden(true)
            configuration.title
        }
    }
}

// MARK: Vue Salles

struct RoomsView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var rooms: [Room] = []
    @State private var guests: [RoomGuestInfo] = []
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            let shown = guests.filter(\.shown)
            if !shown.isEmpty {
                RoomGuestsPanel(guests: shown)
                Rectangle().fill(theme.line).frame(height: 1)
            }
            roomsContent
        }
        .task { await reload() }
        .onChange(of: model.lastDataAt) { _, _ in Task { await reload() } }
    }

    @ViewBuilder var roomsContent: some View {
        Group {
            if rooms.isEmpty {
                emptyState
            } else {
                HSplitView {
                    List(selection: $model.roomSelection) {
                        ForEach(rooms) { r in RoomRow(room: r).tag(r.id) }
                    }
                    .frame(minWidth: 280, idealWidth: 340)
                    .accessibilityLabel("Rooms")
                    Group {
                        if let id = model.roomSelection, rooms.contains(where: { $0.id == id }) {
                            RoomDetail(roomID: id)
                        } else {
                            EmptyState(symbol: "person.3", title: "No room selected",
                                       message: "Choose a room in the list to follow the discussion between its sessions.") { EmptyView() }
                        }
                    }
                    .frame(minWidth: 420, maxWidth: .infinity)
                }
            }
        }
    }

    func reload() async {
        rooms = await model.loadRooms()
        guests = await model.loadRoomGuests()
        loaded = true
        if model.roomSelection == nil { model.roomSelection = rooms.first?.id }
    }

    var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.3").font(.system(size: 34)).foregroundStyle(theme.muted).accessibilityHidden(true)
            Text(loaded ? "No rooms" : "Loading…").font(Typo.viewTitle)
            Text("A room gets several of your sessions to discuss a topic. In the Sessions view, choose two or more (⌘-click), then “Open a room…” in the context menu. Sleeping sessions answer without being woken.")
                .multilineTextAlignment(.center).foregroundStyle(theme.muted).frame(maxWidth: 460)
            Button("Go to sessions") { model.pane = .sessions }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct RoomRow: View {
    @Environment(\.theme) private var theme
    let room: Room

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(room.subject).font(Typo.body).lineLimit(2)
            Text(room.participants.map { OwnerPrefix.split($0.name)?.rest ?? $0.name }.joined(separator: " · "))
                .font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(1)
            Text(Format.ago(room.createdAt * 1000))
                .font(Typo.monoSmall).foregroundStyle(theme.muted)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct RoomDetail: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let roomID: String
    @State private var thread: RoomThread?
    @State private var failed = false
    @State private var showPrompt = false

    var body: some View {
        VStack(spacing: 0) {
            if let t = thread {
                header(t)
                Rectangle().fill(theme.line).frame(height: 1)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(t.messages.enumerated()), id: \.offset) { i, m in
                                if m.kind == .brief {
                                    DisclosureGroup(isExpanded: $showPrompt) {
                                        Text(m.text).font(Typo.mono).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    } label: { Text("Host's instructions").font(Typo.section).foregroundStyle(theme.muted) }
                                    .id(i)
                                } else {
                                    RoomBubble(message: m).id(i)
                                }
                            }
                            if t.messages.count <= 1 {
                                Text("The host is starting: messages appear here as the discussion goes.")
                                    .font(Typo.secondary).foregroundStyle(theme.muted)
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: t.messages.count) { _, n in withAnimation { proxy.scrollTo(n - 1, anchor: .bottom) } }
                }
            } else if failed {
                VStack(spacing: 8) {
                    Text("Thread unreadable for now.").foregroundStyle(theme.muted)
                    Button("Try again") { Task { await load() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: roomID) { thread = nil; await load() }
        .onChange(of: model.lastDataAt) { _, _ in Task { await load() } }
        .onChange(of: model.daemonConnected) { _, on in if on { Task { await load() } } }
    }

    func load() async {
        let id = roomID
        let t = await model.loadRoomThread(id)
        guard id == roomID else { return }
        if let t { thread = t; failed = false } else if thread == nil { failed = true }
    }

    func header(_ t: RoomThread) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(t.room.subject).font(Typo.viewTitle).lineLimit(2)
                Text(L(format: "%lld participants · %@", t.room.participants.count, Rooms.roundsLabel(t.room.maxRounds))
                     + (t.room.stopReason == "budget" ? L(" · stopped at the budget") : t.room.stopReason == "manual" ? L(" · stopped") : ""))
                    .font(Typo.secondary).foregroundStyle(theme.muted)
                ForEach(t.room.participants.compactMap(\.remote?.handle), id: \.self) { h in
                    Text(verbatim: L(format: "%@: %@", h, Self.inviteLine(t.invites[h]))).font(Typo.secondary).foregroundStyle(theme.muted)
                }
            }
            Spacer()
            if let total = t.costs["total"] {
                let usd = { (v: Double) in TaskLabels.cost(v) ?? "" }
                let over = t.room.maxUSD.map { total >= $0 * Rooms.warnShare } ?? false
                VStack(alignment: .trailing, spacing: 1) {
                    Text(t.room.maxUSD.map { "\(usd(total)) / \(usd($0))" } ?? usd(total)).font(Typo.mono)
                        .foregroundStyle(over ? theme.warn : theme.text)
                    Text(t.room.stopReason == "budget" ? "stopped: budget reached" : t.room.stopReason == "manual" ? "stopped manually" : "at API prices")
                        .font(Typo.monoSmall).foregroundStyle(t.room.stopReason == "budget" ? theme.warn : theme.muted)
                }
                .help(costHelp(t))
                .accessibilityElement(children: .combine)
            }
            Button("Go to the host") {
                if let s = model.session(t.room.animatorSessionID) { model.open(s) }
            }
            .disabled(model.session(t.room.animatorSessionID) == nil)
            .help("To step in: write to the host in its tab.")
            if t.room.stoppedAt == nil, model.session(t.room.animatorSessionID)?.state.isLive == true {
                Button("Stop", role: .destructive) {
                    Task { await model.act("rooms.stop", ["id": .string(t.room.id)]); await load() }
                }
                .help("Puts the host to sleep: the room stops, with no summary. The thread stays here and the tab can be resumed.")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// State of a teammate's invitation, as seen by the host.
    static func inviteLine(_ i: RoomInviteInfo?) -> String {
        guard let i else { return L("invitation not sent") }
        switch i.status {
        case .pending: return L("invitation pending")
        case .accepted: return i.sessionTitle.map { L(format: "accepted, with their session “%@”", $0) } ?? L("accepted")
        case .declined: return L("declined the invitation")
        case .left: return L("withdrew their session")
        case .close: return L("room closed")
        }
    }

    func costHelp(_ t: RoomThread) -> String {
        let parts = t.costs.filter { $0.key != "total" }.sorted { $0.value > $1.value }
            .map { L(format: "%@: %@", $0.key, TaskLabels.cost($0.value) ?? "") }
        return (parts + [L("Participants: since the room opened, other work included.")]).joined(separator: "\n")
    }
}

struct RoomBubble: View {
    @Environment(\.theme) private var theme
    let message: RoomMessage

    var outgoing: Bool { message.kind == .send || message.kind == .user }

    var title: String {
        switch message.kind {
        case .send: L(format: "Host → %@", name(message.to ?? "?"))
        case .reception: L(format: "%@ → host", name(message.from))
        case .user: L("You → host")
        default: L("Host")
        }
    }

    func name(_ n: String) -> String { OwnerPrefix.split(n)?.rest ?? n }

    var body: some View {
        HStack {
            if outgoing { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Typo.section).foregroundStyle(message.kind == .animator ? theme.accent : theme.muted)
                Text(LocalizedStringKey(message.text)).font(Typo.body).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(message.kind == .animator ? theme.raise : theme.panel))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.cardLine))
            if !outgoing { Spacer(minLength: 40) }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Received invitations

/// Teammates' rooms this Mac is invited to: accept (choosing the session that will answer and a cap),
/// decline, or withdraw your session.
struct RoomGuestsPanel: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let guests: [RoomGuestInfo]
    @State private var accepting: RoomGuestInfo?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Colleagues' rooms").font(Typo.section).foregroundStyle(theme.muted)
            ForEach(guests) { g in row(g) }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $accepting) { g in RoomGuestAcceptSheet(guest: g) }
    }

    func row(_ g: RoomGuestInfo) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: L(format: "“%@”", g.subject)).font(Typo.body).lineLimit(2)
                Text(verbatim: detail(g)).font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(2)
            }
            Spacer()
            switch g.status {
            case .pending:
                Button("Decline") { decline(g) }
                Button("Accept…") { accepting = g }.keyboardShortcut(.defaultAction)
            case .accepted:
                Button("Withdraw my session") { decline(g) }
                    .help("The room goes on without it: further questions are refused.")
            default:
                EmptyView()
            }
        }
        .accessibilityElement(children: .combine)
    }

    func detail(_ g: RoomGuestInfo) -> String {
        var parts = [g.team.map { L(format: "from %@ · %@", g.owner, $0) } ?? L(format: "from %@", g.owner)]
        switch g.status {
        case .accepted:
            if let t = g.sessionTitle { parts.append(L(format: "your session “%@”", t)) }
            let spent = TaskLabels.cost(g.spentUSD) ?? ""
            parts.append(g.maxUSD.map { L(format: "%@ of %@", spent, TaskLabels.cost($0) ?? "") } ?? spent)
            parts.append(L(format: "%lld question(s)", Int64(g.questions)))
        default:
            parts.append(Self.statusLabel(g.status))
        }
        return parts.joined(separator: " · ")
    }

    static func statusLabel(_ s: RoomRemote.Status) -> String {
        switch s {
        case .pending: L("invitation pending")
        case .accepted: L("invitation accepted")
        case .declined: L("declined")
        case .left: L("session withdrawn")
        case .close: L("room closed")
        }
    }

    func decline(_ g: RoomGuestInfo) {
        error = nil
        Task { await model.act("rooms.decline", ["id": .string(g.id)], onRefused: { error = $0 }) }
    }
}

struct RoomGuestAcceptSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    let guest: RoomGuestInfo
    @State private var session = ""
    @State private var cap = RoomRemote.defaultGuestBudget
    @State private var error: String?
    @State private var busy = false

    /// Sessions that can answer: open, sleeping or stopped, not archived; most recent first.
    var choices: [SessionSummary] {
        Array(model.sessions.filter { $0.state != .archived }
            .sorted { ($0.lastMessageAt ?? 0) > ($1.lastMessageAt ?? 0) }.prefix(40))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Join \(guest.owner)'s room").font(Typo.viewTitle)
            Text(verbatim: L(format: "“%@”", guest.subject)).font(Typo.body.weight(.semibold))
            Text("The chosen session answers the host's questions from its context, through a copy: without tools, without being woken or changed, under your Claude account. Secrets found in its answers are masked before they leave. You can withdraw it at any time.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            Picker("Session", selection: $session) {
                Text("Choose…").tag("")
                ForEach(choices, id: \.id) { s in
                    Text(verbatim: s.project.map { "\(s.title) · \(($0 as NSString).lastPathComponent)" } ?? s.title).tag(s.id)
                }
            }
            Stepper(value: $cap, in: 0.5...20, step: 0.5) {
                Text("Cap: \(TaskLabels.cost(cap) ?? "") at API prices for the whole room")
            }
            Text("At the cap, further questions are refused. The first question to a large session costs the most: it rereads its whole context.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Accept") { accept() }.keyboardShortcut(.defaultAction).disabled(busy || session.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    func accept() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            let r = await model.act("rooms.accept", ["id": .string(guest.id), "session": .string(session), "max_usd": .double(cap)],
                                    onRefused: { error = $0 })
            if r != nil { dismiss() }
        }
    }
}
