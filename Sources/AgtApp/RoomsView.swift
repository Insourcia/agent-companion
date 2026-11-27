import AgtCore
import SwiftUI

/// Salles : discussions entre sessions ouvertes, menées par une session animatrice (`Rooms`). Ouverture depuis
/// la liste des sessions (sélection de 2 à 6 sessions ouvertes, « Ouvrir une salle… »), fil relu dans le
/// transcript de l'animatrice, coût au tarif API.

/// Sessions choisies pour une salle : présenté en feuille par la vue racine.
struct RoomCandidates: Identifiable {
    let id = UUID()
    var sessions: [SessionSummary]
}

struct RoomThread {
    var room: Room
    var messages: [RoomMessage]
    var costs: [String: Double]
    /// Invitations envoyées aux collègues (`RoomRemote`), par identité.
    var invites: [String: RoomInviteInfo] = [:]
}

/// Invitation d'un collègue, vue de l'hôte.
struct RoomInviteInfo: Hashable {
    var handle: String
    var status: RoomRemote.Status
    var sessionTitle: String?
}

/// Équipe de l'espace et ses membres (soi exclu), à inviter dans une salle.
struct ColleagueTeam: Hashable {
    var bus: String
    var name: String
    var members: [String]

    static func parse(_ v: JSONValue?) -> [ColleagueTeam] {
        (v?.arrayValue ?? []).compactMap { t in
            guard let bus = t["bus"]?.stringValue else { return nil }
            return ColleagueTeam(bus: bus, name: t["nom"]?.stringValue ?? bus, members: (t["membres"]?.arrayValue ?? []).compactMap(\.stringValue))
        }.filter { !$0.members.isEmpty }
    }
}

/// Invitation reçue dans la salle d'un collègue (côté invité).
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
        guard let id = v["id"]?.stringValue, let st = v["statut"]?.stringValue.flatMap(RoomRemote.Status.init(rawValue:)) else { return nil }
        return RoomGuestInfo(id: id, owner: v["de"]?.stringValue ?? "?", subject: v["sujet"]?.stringValue ?? "", team: v["equipe"]?.stringValue,
                             status: st, sessionTitle: v["session_titre"]?.stringValue, spentUSD: v["depense_usd"]?.doubleValue ?? 0,
                             maxUSD: v["plafond_usd"]?.doubleValue, questions: Int(v["questions"]?.intValue ?? 0),
                             createdAt: v["le"]?.intValue ?? 0, answeredAt: v["derniere_question"]?.intValue)
    }

    /// Encore utile à montrer : en attente, acceptée, ou close depuis moins d'un jour.
    var shown: Bool {
        status == .attente || status == .acceptee || nowMs() - max(createdAt, answeredAt ?? 0) < 86_400_000
    }
}

extension AppModel {
    func proposeRoom(_ l: [SessionSummary]) {
        // Les sessions endormies ou arrêtées restent endormies : l'animatrice les interroge par `agco demander`.
        roomCandidates = RoomCandidates(sessions: l.filter { $0.state.isLive || ($0.state.isResumable && $0.state != .archivee) })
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
            guard let a = i["a"]?.stringValue, let st = i["statut"]?.stringValue.flatMap(RoomRemote.Status.init(rawValue:)) else { continue }
            invites[a] = RoomInviteInfo(handle: a, status: st, sessionTitle: i["session"]?.stringValue)
        }
        return RoomThread(room: room, messages: msgs, costs: costs, invites: invites)
    }

    func loadColleagueTeams() async -> [ColleagueTeam] {
        guard daemonConnected, let r = try? await client.call("salles.collegues") else { return [] }
        return ColleagueTeam.parse(r)
    }

    func loadRoomGuests() async -> [RoomGuestInfo] {
        guard daemonConnected, let r = try? await client.call("salles.invitations") else { return [] }
        return (r.arrayValue ?? []).compactMap(RoomGuestInfo.parse)
    }
}

// MARK: Ouverture

struct RoomSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    let candidates: RoomCandidates
    /// Équipes de l'espace, données d'avance (aperçus) ; sinon lues au démon.
    var initialTeams: [ColleagueTeam]?

    @State private var teams: [ColleagueTeam] = []
    @State private var invited: [RoomRemote.Colleague] = []
    @State private var subject = ""
    @State private var rounds = 3
    @State private var budget: Double?
    /// Limites que l'utilisateur peut lever : nombre de tours, plafond de dépense.
    @State private var limitRounds = true
    @State private var capBudget = true
    @State private var prompt: String?
    @State private var error: String?
    @State private var busy = false
    /// Dossier où s'ouvre l'animatrice ; nil : celui de la première participante (choix du démon).
    @State private var animatorDir: String?

    /// Dossiers des participantes, sans doublon, dans l'ordre de la sélection.
    var sessionDirs: [String] {
        candidates.sessions.compactMap(\.cwd).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }
    var cwdParam: JSONValue { animatorDir.map { .string($0) } ?? .null }

    var ids: [JSONValue] { candidates.sessions.map { .string($0.id) } }
    var total: Int { candidates.sessions.count + invited.count }
    var tooFew: Bool { candidates.sessions.isEmpty || total < 2 }
    /// Budget choisi, sinon celui que propose le nombre de sessions et de tours.
    var maxUSD: Double { budget ?? Rooms.suggestedBudget(participants: total, rounds: rounds) }
    var roundsParam: JSONValue { .int(Int64(limitRounds ? rounds : Rooms.unlimitedRounds)) }
    var budgetParam: JSONValue { capBudget ? .double(maxUSD) : .null }
    var colleaguesParam: JSONValue { .array(invited.map { ["bus": .string($0.bus), "a": .string($0.handle)] }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Ouvrir une salle").font(Typo.viewTitle)
            Text("Une session animatrice s'ouvre dans un nouvel onglet. Elle écrit aux sessions ouvertes avec la messagerie de Claude Code et interroge les endormies sans les réveiller, confronte les réponses, puis te rend une synthèse.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                Text("Participantes").font(Typo.section).foregroundStyle(theme.muted)
                ForEach(candidates.sessions, id: \.id) { s in
                    HStack(spacing: 6) {
                        Label(s.title, systemImage: "circle.fill").labelStyle(RoomDotLabel(live: s.state.isLive)).font(Typo.body).lineLimit(1)
                        if !s.state.isLive { Text("répond sans être réveillée").font(Typo.secondary).foregroundStyle(theme.muted) }
                    }
                }
                ForEach(invited, id: \.self) { c in
                    HStack(spacing: 6) {
                        Label(c.handle, systemImage: "person.crop.circle").font(Typo.body).lineLimit(1)
                        Text("session d'un collègue, choisie par lui en acceptant").font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                }
                if tooFew {
                    Text(teams.isEmpty ? "Choisis au moins deux sessions dans la liste (⌘-clic), puis « Ouvrir une salle… »."
                                       : "Choisis au moins une de tes sessions, et une autre session ou un collègue.")
                        .font(Typo.secondary).foregroundStyle(theme.warn)
                }
            }

            if prompt == nil, !teams.isEmpty { colleaguesPicker }

            if prompt == nil {
                TextField("Sujet de la discussion", text: $subject).textFieldStyle(.roundedBorder)
                    .onSubmit { draft() }
                HStack {
                    Toggle("Limiter les tours", isOn: $limitRounds).toggleStyle(.checkbox)
                    if limitRounds {
                        Stepper(value: $rounds, in: Rooms.roundsRange) { Text("\(rounds) tour\(rounds > 1 ? "s" : "") au plus") }
                    } else {
                        Text("l'animatrice conclut quand les positions ont convergé").font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                }
                HStack {
                    Toggle("Plafond de dépense", isOn: $capBudget).toggleStyle(.checkbox)
                    if capBudget {
                        Stepper(value: Binding(get: { maxUSD }, set: { budget = $0 }), in: 0.5...20, step: 0.5) {
                            Text("Budget : \(TaskLabels.cost(maxUSD) ?? "") au tarif API")
                        }
                    }
                }
                Text(capBudget
                     ? "Compte environ 0,40 $ par session au premier tour, animatrice comprise : chaque participante relit tout son contexte. L'app te prévient à 80 % du budget et arrête la salle en l'atteignant : l'animatrice est endormie, sans synthèse."
                     : "Compte environ 0,40 $ par session au premier tour, animatrice comprise : chaque participante relit tout son contexte. Sans plafond, la salle tourne jusqu'à la synthèse ou jusqu'à ce que tu l'arrêtes ; le coût reste affiché dans Salles.")
                    .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                animatorDirPicker
            } else {
                Text("Consigne de l'animatrice : relis-la, tu peux la modifier. Une participante agit sur ce qu'on lui demande, dans la limite de ses permissions.")
                    .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                TextEditor(text: Binding(get: { prompt ?? "" }, set: { prompt = $0 }))
                    .font(Typo.mono).frame(minHeight: 220)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.line))
            }

            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true) }

            HStack {
                if prompt != nil { Button("Retour") { prompt = nil } }
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                if prompt == nil {
                    Button("Préparer la consigne") { draft() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || tooFew || subject.trimmingCharacters(in: .whitespaces).isEmpty)
                } else {
                    Button("Ouvrir la salle") { open() }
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

    /// Dossier de l'animatrice : celui d'une participante, ou un autre choisi dans le Finder.
    var animatorDirPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Picker("Dossier de l'animatrice", selection: Binding(get: { animatorDir ?? sessionDirs.first ?? "" },
                                                                     set: { animatorDir = $0 })) {
                    ForEach(sessionDirs, id: \.self) { Text(verbatim: Format.path($0)).tag($0) }
                    if let d = animatorDir, !sessionDirs.contains(d) { Text(verbatim: Format.path(d)).tag(d) }
                    if sessionDirs.isEmpty, animatorDir == nil { Text(verbatim: "~").tag("") }
                }
                Button("Autre…") { chooseAnimatorDir() }
            }
            Text("L'animatrice s'ouvre dans ce dossier et en charge les consignes (CLAUDE.md, skills, réglages).")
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

    /// Collègues de l'espace à inviter : chacun choisira sa session en acceptant.
    var colleaguesPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Inviter des collègues").font(Typo.section).foregroundStyle(theme.muted)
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
            Text("Le collègue accepte dans son app et choisit sa session : elle répond depuis son Mac, sans outils et sous son compte, et ce qu'elle coûte reste chez lui. Les échanges passent chiffrés par l'espace.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    func draft() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            let params: [String: JSONValue] = ["ids": .array(ids), "subject": .string(subject), "rounds": roundsParam,
                                               "max_usd": budgetParam, "collegues": colleaguesParam, "cwd": cwdParam]
            let r = await model.act("rooms.draft", params, onRefused: { error = $0 })
            if let p = r?["prompt"]?.stringValue { prompt = p }
        }
    }

    func open() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            let r = await model.act("rooms.open", ["ids": .array(ids), "subject": .string(subject), "rounds": roundsParam,
                                                   "max_usd": budgetParam, "prompt": .string(prompt ?? ""), "ask": true,
                                                   "collegues": colleaguesParam, "cwd": cwdParam],
                                    onRefused: { error = $0 })
            guard let r, let room = try? r["room"]?.decode(Room.self) else { return }
            AppModel.bringTerminalForward(r["terminal_bundle"]?.stringValue)
            model.roomSelection = room.id
            model.pane = .salles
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
                    .accessibilityLabel("Salles")
                    Group {
                        if let id = model.roomSelection, rooms.contains(where: { $0.id == id }) {
                            RoomDetail(roomID: id)
                        } else {
                            EmptyState(symbol: "person.3", title: "Aucune salle choisie",
                                       message: "Choisis une salle dans la liste pour suivre la discussion entre ses sessions.") { EmptyView() }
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
            Text(loaded ? "Aucune salle" : "Chargement…").font(Typo.viewTitle)
            Text("Une salle fait discuter plusieurs de tes sessions sur un sujet. Dans la vue Sessions, choisis-en deux ou plus (⌘-clic), puis « Ouvrir une salle… » dans le menu contextuel. Les sessions endormies répondent sans être réveillées.")
                .multilineTextAlignment(.center).foregroundStyle(theme.muted).frame(maxWidth: 460)
            Button("Aller aux sessions") { model.pane = .sessions }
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
                                if m.kind == .consigne {
                                    DisclosureGroup(isExpanded: $showPrompt) {
                                        Text(m.text).font(Typo.mono).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    } label: { Text("Consigne de l'animatrice").font(Typo.section).foregroundStyle(theme.muted) }
                                    .id(i)
                                } else {
                                    RoomBubble(message: m).id(i)
                                }
                            }
                            if t.messages.count <= 1 {
                                Text("L'animatrice démarre : les messages apparaissent ici au fil de la discussion.")
                                    .font(Typo.secondary).foregroundStyle(theme.muted)
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: t.messages.count) { _, n in withAnimation { proxy.scrollTo(n - 1, anchor: .bottom) } }
                }
            } else if failed {
                VStack(spacing: 8) {
                    Text("Fil illisible pour l'instant.").foregroundStyle(theme.muted)
                    Button("Réessayer") { Task { await load() } }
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
                Text("\(t.room.participants.count) participantes · \(Rooms.roundsLabel(t.room.maxRounds))"
                     + (t.room.stopReason == "budget" ? " · arrêtée au budget" : t.room.stopReason == "manuel" ? " · arrêtée" : ""))
                    .font(Typo.secondary).foregroundStyle(theme.muted)
                ForEach(t.room.participants.compactMap(\.remote?.handle), id: \.self) { h in
                    Text(verbatim: "\(h) : \(Self.inviteLine(t.invites[h]))").font(Typo.secondary).foregroundStyle(theme.muted)
                }
            }
            Spacer()
            if let total = t.costs["total"] {
                let usd = { (v: Double) in TaskLabels.cost(v) ?? "" }
                let over = t.room.maxUSD.map { total >= $0 * Rooms.warnShare } ?? false
                VStack(alignment: .trailing, spacing: 1) {
                    Text(t.room.maxUSD.map { "\(usd(total)) / \(usd($0))" } ?? usd(total)).font(Typo.mono)
                        .foregroundStyle(over ? theme.warn : theme.text)
                    Text(t.room.stopReason == "budget" ? "arrêtée : budget atteint" : t.room.stopReason == "manuel" ? "arrêtée" : "au tarif API")
                        .font(Typo.monoSmall).foregroundStyle(t.room.stopReason == "budget" ? theme.warn : theme.muted)
                }
                .help(costHelp(t))
                .accessibilityElement(children: .combine)
            }
            Button("Aller à l'animatrice") {
                if let s = model.session(t.room.animatorSessionID) { model.open(s) }
            }
            .disabled(model.session(t.room.animatorSessionID) == nil)
            .help("Pour intervenir : écris à l'animatrice dans son onglet.")
            if t.room.stoppedAt == nil, model.session(t.room.animatorSessionID)?.state.isLive == true {
                Button("Arrêter", role: .destructive) {
                    Task { await model.act("rooms.stop", ["id": .string(t.room.id)]); await load() }
                }
                .help("Endort l'animatrice : la salle s'arrête, sans synthèse. Le fil reste ici et l'onglet se reprend.")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// État de l'invitation d'un collègue, vu de l'hôte.
    static func inviteLine(_ i: RoomInviteInfo?) -> String {
        guard let i else { return L("invitation non envoyée") }
        switch i.status {
        case .attente: return L("invitation en attente")
        case .acceptee: return i.sessionTitle.map { L(format: "a accepté, avec sa session « %@ »", $0) } ?? L("a accepté")
        case .refusee: return L("a décliné l'invitation")
        case .retiree: return L("a retiré sa session")
        case .close: return L("salle fermée")
        }
    }

    func costHelp(_ t: RoomThread) -> String {
        let parts = t.costs.filter { $0.key != "total" }.sorted { $0.value > $1.value }
            .map { "\($0.key) : \(TaskLabels.cost($0.value) ?? "")" }
        return (parts + ["Participantes : depuis l'ouverture de la salle, autres travaux compris."]).joined(separator: "\n")
    }
}

struct RoomBubble: View {
    @Environment(\.theme) private var theme
    let message: RoomMessage

    var outgoing: Bool { message.kind == .envoi || message.kind == .utilisateur }

    var title: String {
        switch message.kind {
        case .envoi: "Animatrice → \(name(message.to ?? "?"))"
        case .reception: "\(name(message.from)) → animatrice"
        case .utilisateur: "Toi → animatrice"
        default: "Animatrice"
        }
    }

    func name(_ n: String) -> String { OwnerPrefix.split(n)?.rest ?? n }

    var body: some View {
        HStack {
            if outgoing { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Typo.section).foregroundStyle(message.kind == .animatrice ? theme.accent : theme.muted)
                Text(LocalizedStringKey(message.text)).font(Typo.body).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(message.kind == .animatrice ? theme.raise : theme.panel))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.cardLine))
            if !outgoing { Spacer(minLength: 40) }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Invitations reçues

/// Salles de collègues où ce Mac est invité : accepter (en choisissant la session qui répondra et un plafond),
/// décliner, ou retirer sa session.
struct RoomGuestsPanel: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let guests: [RoomGuestInfo]
    @State private var accepting: RoomGuestInfo?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Salles de collègues").font(Typo.section).foregroundStyle(theme.muted)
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
                Text(verbatim: "« \(g.subject) »").font(Typo.body).lineLimit(2)
                Text(verbatim: detail(g)).font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(2)
            }
            Spacer()
            switch g.status {
            case .attente:
                Button("Décliner") { decline(g) }
                Button("Accepter…") { accepting = g }.keyboardShortcut(.defaultAction)
            case .acceptee:
                Button("Retirer ma session") { decline(g) }
                    .help("La salle continue sans elle : les questions suivantes reçoivent un refus.")
            default:
                EmptyView()
            }
        }
        .accessibilityElement(children: .combine)
    }

    func detail(_ g: RoomGuestInfo) -> String {
        var parts = [g.team.map { L(format: "de %@ · %@", g.owner, $0) } ?? L(format: "de %@", g.owner)]
        switch g.status {
        case .acceptee:
            if let t = g.sessionTitle { parts.append(L(format: "ta session « %@ »", t)) }
            let spent = TaskLabels.cost(g.spentUSD) ?? ""
            parts.append(g.maxUSD.map { L(format: "%@ sur %@", spent, TaskLabels.cost($0) ?? "") } ?? spent)
            parts.append(L(format: "%lld question(s)", Int64(g.questions)))
        default:
            parts.append(Self.statusLabel(g.status))
        }
        return parts.joined(separator: " · ")
    }

    static func statusLabel(_ s: RoomRemote.Status) -> String {
        switch s {
        case .attente: L("invitation en attente")
        case .acceptee: L("acceptée")
        case .refusee: L("déclinée")
        case .retiree: L("session retirée")
        case .close: L("salle fermée")
        }
    }

    func decline(_ g: RoomGuestInfo) {
        error = nil
        Task { await model.act("salles.decliner", ["id": .string(g.id)], onRefused: { error = $0 }) }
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

    /// Sessions qui peuvent répondre : ouvertes, endormies ou arrêtées, pas archivées ; les plus récentes d'abord.
    var choices: [SessionSummary] {
        Array(model.sessions.filter { $0.state != .archivee }
            .sorted { ($0.lastMessageAt ?? 0) > ($1.lastMessageAt ?? 0) }.prefix(40))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rejoindre la salle de \(guest.owner)").font(Typo.viewTitle)
            Text(verbatim: "« \(guest.subject) »").font(Typo.body.weight(.semibold))
            Text("La session choisie répond aux questions de l'animatrice depuis son contexte, par une copie : sans outils, sans être réveillée ni modifiée, sous ton compte Claude. Les secrets repérés dans ses réponses sont masqués avant de partir. Tu peux la retirer à tout moment.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            Picker("Session", selection: $session) {
                Text("Choisir…").tag("")
                ForEach(choices, id: \.id) { s in
                    Text(verbatim: s.project.map { "\(s.title) · \(($0 as NSString).lastPathComponent)" } ?? s.title).tag(s.id)
                }
            }
            Stepper(value: $cap, in: 0.5...20, step: 0.5) {
                Text("Plafond : \(TaskLabels.cost(cap) ?? "") au tarif API pour toute la salle")
            }
            Text("Au plafond, les questions suivantes reçoivent un refus. La première question d'une grosse session coûte le plus : elle relit tout son contexte.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Accepter") { accept() }.keyboardShortcut(.defaultAction).disabled(busy || session.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    func accept() {
        busy = true; error = nil
        Task {
            defer { busy = false }
            let r = await model.act("salles.accepter", ["id": .string(guest.id), "session": .string(session), "plafond_usd": .double(cap)],
                                    onRefused: { error = $0 })
            if r != nil { dismiss() }
        }
    }
}
