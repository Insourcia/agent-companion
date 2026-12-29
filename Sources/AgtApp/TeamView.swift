import AgtCore
import SwiftUI

/// Team pane data, read from the daemon or provided by a snapshot (`TeamDemo`).
struct TeamData {
    var spaces: [SpaceStatus] = []
    var status: [String: TeamStatus] = [:]
    var statusError: [String: String] = [:]
    var invitations: [String: [PendingInvitation]] = [:]
    var received: [String: [ReceivedInvitation]] = [:]
    /// "Same topic" cards of the chosen team, if they run on its bus.
    var cards: TeamSpaceView?
    var cardsEnabled = false
    /// Space buses turned off (`bus.space.off`).
    var messagesOff: Set<String> = []
    /// This Mac in peer to peer: node, relays (`peer.status`).
    var peer: PeerStatus?
    var loaded = false
    /// Peer-to-peer teams this Mac shares its quotas with (`peer.quotas`).
    var quotaShare: Set<String> = []
    /// Account-loan metadata per peer-to-peer team. Never contains a token.
    var accountLoans: [String: [AccountLoanRecord]] = [:]
}

/// What `peer.status` says about this Mac's node, on top of the shape of a space.
struct PeerStatus: Decodable {
    var peer: String?
    var relays: [String]
    var node: Node

    struct Node: Decodable {
        var available: Bool
        var running: Bool
        var error: String?
        var relays: [Relay]?
        var connected: Int?
    }
    struct Relay: Decodable { var id: String; var reserved: Bool }
}

/// Chosen team: a server and a team on that server.
struct TeamRef: Hashable {
    var server: String
    var team: String
    var key: String { server + " " + team }
    var bus: String { isPeer ? "peer-" + team : "espace-" + team }
    /// Peer-to-peer team: no server, its calls go through `peer.*`.
    var isPeer: Bool { server == PeerTeam.server }
}

/// Settings › Team: a single entry point to join, invite, configure features and check security.
///
/// Without a team: the joining flow (invitation link, code received by email, automatic approval by the inviter),
/// or creating a team. With one or more teams: the chosen team's sheet.
struct TeamView: View {
    @EnvironmentObject var model: AppModel
    var demo: TeamDemo?

    @State private var data = TeamData()
    @AppStorage("equipe.choisie") private var chosenKey = ""
    /// The user asked to join or create another team.
    @State private var addingTeam = false
    @State private var busy = false
    @State private var message: String?
    @State private var tab: Tab = .members
    @State private var lendingTeam: TeamRef?

    enum Tab: String, CaseIterable { case members = "membres", features = "fonctions", kit, security = "securite" }

    var body: some View {
        Group {
            if showsOnboarding {
                TeamOnboarding(demo: demo, waiting: waitingJoin, canCancel: !allTeams.isEmpty,
                                 cancel: { addingTeam = false; model.pendingInvitationLink = nil }, done: { addingTeam = false; load() })
            } else if let ref = selected {
                teamPage(ref)
            } else {
                Form { Section { ProgressView().controlSize(.small) } }.formStyle(.grouped)
            }
        }
        .onAppear {
            if let demo { data = demo.data; if let t = demo.tab { tab = t } } else { load() }
        }
        .task {
            // Reread while the pane is open: invitations changing state, members arriving. Not on
            // every daemon event: each reread queries the server for each team.
            guard demo == nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                load()
            }
        }
        .onChange(of: model.pendingInvitationLink, initial: true) { _, l in if l != nil, demo == nil { addingTeam = true } }
        .sheet(isPresented: Binding(get: { lendingTeam != nil }, set: { if !$0 { lendingTeam = nil } })) {
            if let ref = lendingTeam {
                AccountLoanSheet(team: ref.team, devices: data.status[ref.key]?.devices ?? [], profiles: model.profiles) {
                    lendingTeam = nil
                    load()
                }
            }
        }
        .task(id: waitingJoin?.id) {
            // Pending join: reread often, the inviter's approval arrives on its own.
            guard demo == nil, waitingJoin != nil else { return }
            while !Task.isCancelled, waitingJoin != nil {
                try? await Task.sleep(for: .seconds(5))
                for s in data.spaces { _ = try? await model.client.call("space.refresh", ["server": .string(s.server)]) }
                load()
            }
        }
    }

    // MARK: Derived state

    var allTeams: [(SpaceStatus, SpaceStatus.Team)] { data.spaces.flatMap { s in s.teams.map { (s, $0) } } }

    var selected: TeamRef? {
        let refs = allTeams.map { TeamRef(server: $0.0.server, team: $0.1.id) }
        // By default, a readable team rather than an old unreadable one.
        return refs.first { $0.key == chosenKey } ?? refs.first { data.statusError[$0.key] == nil } ?? refs.first
    }

    /// Invitation this Mac replied to and whose approval has not arrived yet.
    var waitingJoin: ReceivedInvitation? { data.spaces.lazy.compactMap { data.received[$0.server]?.first(where: \.responded) }.first }

    var showsOnboarding: Bool {
        data.loaded && (allTeams.isEmpty || addingTeam)
    }

    func space(_ ref: TeamRef) -> SpaceStatus? { data.spaces.first { $0.server == ref.server } }
    func team(_ ref: TeamRef) -> SpaceStatus.Team? { space(ref)?.teams.first { $0.id == ref.team } }

    /// Displayed name of a team: with its creation date if another one has the same name.
    func label(_ s: SpaceStatus, _ t: SpaceStatus.Team) -> String {
        var out = t.name
        if allTeams.filter({ $0.1.name == t.name }).count > 1 {
            out += " · " + (t.created.map { L(format: "created %@", Format.day($0)) } ?? Space.host(s.server))
        }
        if data.statusError[TeamRef(server: s.server, team: t.id).key] != nil { out += " · " + L("unreadable") }
        return out
    }

    // MARK: Sheet

    @ViewBuilder func teamPage(_ ref: TeamRef) -> some View {
        Form {
            header(ref)
            if let err = data.statusError[ref.key] {
                unreadable(ref, err)
            } else {
                Section {
                    Picker("", selection: $tab) {
                        Text("Members").tag(Tab.members)
                        Text("Features").tag(Tab.features)
                        Text("Kit").tag(Tab.kit)
                        Text("Security").tag(Tab.security)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                switch tab {
                case .members: members(ref)
                case .features: features(ref)
                case .kit: kit(ref)
                case .security: security(ref)
                }
            }
            if let message {
                Section { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder func header(_ ref: TeamRef) -> some View {
        let s = space(ref), t = team(ref)
        Section {
            HStack(alignment: .firstTextBaseline) {
                if allTeams.count > 1 {
                    Picker("Team", selection: Binding(get: { ref.key }, set: { chosenKey = $0 })) {
                        ForEach(allTeams, id: \.1.id) { s, t in Text(label(s, t)).tag(TeamRef(server: s.server, team: t.id).key) }
                    }
                    .labelsHidden().fixedSize()
                } else {
                    Text(t?.name ?? "").font(Typo.viewTitle)
                }
                Spacer()
                Button("Join or create a team…") { addingTeam = true }.buttonStyle(.link)
            }
            if let s, ref.isPeer {
                Text(L(format: "Peer to peer, no server · you: %@ · %@", s.email, t?.role == "admin" ? L("admin") : L("member")))
                    .font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
            } else if let s {
                Text(L(format: "%@ · signed in as %@ · %@", Space.host(s.server), s.email,
                       t?.role == "admin" ? L("admin") : L("member")))
                    .font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder func unreadable(_ ref: TeamRef, _ err: String) -> some View {
        Section("Team unreadable on this Mac") {
            Text(err).font(Typo.secondary).foregroundStyle(.orange).textSelection(.enabled)
            Text("An old team, or this Mac never received its keys. If it is no longer used, leaving it removes it from this list.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            Button("Leave this team", role: .destructive) {
                guard let s = space(ref) else { return }
                if ref.isPeer { run("peer.team.leave", ["team": .string(ref.team)]); return }
                run("space.member.remove", ["server": .string(ref.server), "team": .string(ref.team), "account": .string(s.accountID)])
            }.disabled(busy)
        }
    }

    // MARK: Members

    @ViewBuilder func members(_ ref: TeamRef) -> some View {
        let st = data.status[ref.key]
        let admin = st?.admin ?? (team(ref)?.role == "admin")
        Section("Members") {
            ForEach(Self.people(st), id: \.account) { p in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.isMe ? L(format: "%@ (you)", p.name) : p.name)
                        Text(p.macs.count == 1 ? p.macs[0] : L(format: "%lld Macs: %@", Int64(p.macs.count), p.macs.joined(separator: ", ")))
                            .font(Typo.secondary).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if p.admin { Text("admin").font(Typo.secondary).foregroundStyle(.secondary) }
                    // Peer to peer: any admin names other admins (the registry keeps at least one).
                    if admin, !p.isMe, ref.isPeer {
                        Button(p.admin ? L("Remove admin role") : L("Make admin")) {
                            run("peer.member.role", ["team": .string(ref.team), "account": .string(p.account), "admin": .bool(!p.admin)])
                        }.disabled(busy)
                    }
                    if admin, !p.isMe {
                        Button("Remove") {
                            if ref.isPeer {
                                run("peer.member.remove", ["team": .string(ref.team), "account": .string(p.account)])
                            } else {
                                run("space.member.remove", ["server": .string(ref.server), "team": .string(ref.team), "account": .string(p.account)])
                            }
                        }.disabled(busy)
                    }
                }
            }
            ForEach(st?.to_confirm ?? [], id: \.id) { dev in
                HStack {
                    Text(L(format: "Another Mac of your account, to add: %@", dev.name ?? dev.id))
                    Spacer()
                    Button("Create a link") { invite(ref, ownMac: true) }.disabled(busy)
                }
            }
            ForEach((data.invitations[ref.key] ?? []).filter { admin || $0.isMine }, id: \.id) { inv in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(inv.isMine ? L("Another of my Macs") : (inv.email.isEmpty ? L("Invitation link") : inv.email))
                        Text(Self.invitationLabel(inv)).font(Typo.secondary)
                            .foregroundStyle(inv.status == .proof_invalid ? Color.red : Color.secondary)
                    }
                    Spacer()
                    Button("Cancel") {
                        if ref.isPeer {
                            run("peer.invitation.cancel", ["team": .string(ref.team), "invitation": .string(inv.id)])
                        } else {
                            run("space.invitation.cancel", ["server": .string(ref.server), "team": .string(ref.team), "invitation": .string(inv.id)])
                        }
                    }.disabled(busy)
                }
            }
            if admin { InviteRow(demoLink: demo?.link, peer: ref.isPeer) { email, done in invite(ref, email: email, done: done) } }
        }
    }

    /// `name`: display name in peer to peer, address in a space.
    struct Person { var account: String; var name: String; var admin: Bool; var isMe: Bool; var macs: [String] }

    static func people(_ st: TeamStatus?) -> [Person] {
        var out: [Person] = []
        for d in st?.devices ?? [] {
            let mac = d.name ?? d.id
            if let i = out.firstIndex(where: { $0.account == d.account }) {
                out[i].macs.append(mac); out[i].admin = out[i].admin || d.admin; out[i].isMe = out[i].isMe || d.isMe
            } else {
                out.append(Person(account: d.account, name: d.person ?? d.email ?? d.account, admin: d.admin, isMe: d.isMe, macs: [mac]))
            }
        }
        return out.sorted { ($0.isMe ? 0 : 1, $0.name) < ($1.isMe ? 0 : 1, $1.name) }
    }

    static func invitationLabel(_ inv: PendingInvitation) -> String {
        switch inv.status {
        case .pending: L(format: "Link sent, valid until %@", Format.day(inv.expire))
        case .proof_ok: L("Joining the team…")
        case .proof_invalid: L("Answered with a wrong link: cancel and invite again")
        case .secret_absent: L("To be approved from the Mac that sent the invitation")
        }
    }

    // MARK: Features

    @ViewBuilder func features(_ ref: TeamRef) -> some View {
        if ref.isPeer {
            Section("Team features") {
                Toggle(isOn: Binding(get: { !data.messagesOff.contains(ref.bus) }, set: { on in
                    if on { data.messagesOff.remove(ref.bus) } else { data.messagesOff.insert(ref.bus) }
                    run("bus.enable", ["bus": .string(ref.bus), "enabled": .bool(on)])
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Messages between sessions")
                        Text("Mac to Mac, end-to-end encrypted. A message to a Mac that is asleep waits on yours and leaves when it is back. Bus threads view.")
                            .font(Typo.secondary).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: Binding(get: { data.quotaShare.contains(ref.team) }, set: { on in
                    if on { data.quotaShare.insert(ref.team) } else { data.quotaShare.remove(ref.team) }
                    run("peer.quotas.share", ["team": .string(ref.team), "share": .bool(on)])
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Share my quotas")
                        Text("Colleagues see in their Quotas view what is left on each of your Claude accounts: 5-hour window, week, per-model limits, reset times and plan. Never your email, sessions or costs. Mac to Mac, end-to-end encrypted.")
                            .font(Typo.secondary).foregroundStyle(.secondary)
                    }
                }
                Button("Lend account access…") { lendingTeam = ref }
                Text("Creates a Claude Code setup token for one colleague's Mac. They can use your subscription without a quota cap; revoking the token is what ends access. Anthropic's consumer terms forbid sharing an account: the risk is yours.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
                Self.peerSoon
            }
            AccountLoanList(records: data.accountLoans[ref.team] ?? []) { load() }
        } else {
            spaceFeatures(ref)
        }
    }

    /// What a peer-to-peer team does not have yet: cards, sends and the kit still need the space.
    static var peerSoon: some View {
        Text("Same topic, session sends and the kit will go Mac to Mac in an upcoming version.")
            .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder func spaceFeatures(_ ref: TeamRef) -> some View {
        Section("Team features") {
            Toggle(isOn: Binding(get: { !data.messagesOff.contains(ref.bus) }, set: { on in
                if on { data.messagesOff.remove(ref.bus) } else { data.messagesOff.insert(ref.bus) }
                run("bus.enable", ["bus": .string(ref.bus), "enabled": .bool(on)])
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Messages between sessions")
                    Text("Your sessions write to your colleagues' sessions and get their answers. Bus threads view.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: Binding(get: { data.cardsEnabled }, set: { on in
                data.cardsEnabled = on
                run("team.set", ["enabled": .bool(on), "bus": .string(ref.bus)])
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Same topic")
                    Text("Tells you when a colleague is already working on the same topic. Each session in the followed repositories publishes a card (repository, branch, title, redacted summary), never the transcript.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            if data.cardsEnabled {
                TeamRepos(ref: ref, teamName: team(ref)?.name ?? "", cards: data.cards, admin: data.status[ref.key]?.admin ?? false, demo: demo != nil) { load() }
            }
            Text("Rooms and session sends also go through the team, with no setting.")
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    // MARK: Kit

    @ViewBuilder func kit(_ ref: TeamRef) -> some View {
        if ref.isPeer {
            Section("Team kit") { Self.peerSoon }
        } else if demo != nil {
            Section("Team kit") {
                Text("No kit published. Publish a folder: kit.json, CLAUDE.md, settings.json, plugins/<name>/.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
        } else {
            Section("Team kit") { KitSection(server: ref.server, team: ref.team) }
        }
    }

    // MARK: Security

    @ViewBuilder func security(_ ref: TeamRef) -> some View {
        let st = data.status[ref.key], s = space(ref)
        if ref.isPeer {
            Section {
                peerSecurityRows(ref, st, s)
            } footer: {
                Text("The team registry is signed and copied to every member's Mac. The relay connects Macs and sees their identifiers and IP addresses, never the content.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
            PeerRelaysSection(status: data.peer, demo: demo != nil) { load() }
        } else {
            Section {
                securityRows(ref, st, s)
            } footer: {
                Text("Everything that goes through the team is encrypted by the Macs: the server sees who writes, when and how much, never what.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder func peerSecurityRows(_ ref: TeamRef, _ st: TeamStatus?, _ s: SpaceStatus?) -> some View {
        if let st {
            LabeledContent("Team fingerprint") { Text(st.team_fingerprint).font(Typo.mono).textSelection(.enabled) }
            LabeledContent("Team key", value: L(format: "epoch %lld", Int64(st.epoch)))
        }
        if let s {
            LabeledContent("This Mac", value: L(format: "%@ · keys: %@", s.deviceName, SpaceStatus.keysLabel(s.keys)))
            if let fp = s.fingerprint { LabeledContent("This Mac's fingerprint") { Text(fp).font(Typo.mono).textSelection(.enabled) } }
        }
        if let p = data.peer?.peer {
            LabeledContent("Peer ID") { Text(p).font(Typo.monoSmall).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
        }
        HStack {
            Spacer()
            Button("Leave this team", role: .destructive) { run("peer.team.leave", ["team": .string(ref.team)]) }
        }.disabled(busy)
    }

    @ViewBuilder func securityRows(_ ref: TeamRef, _ st: TeamStatus?, _ s: SpaceStatus?) -> some View {
        if let st {
            LabeledContent("Team fingerprint") { Text(st.team_fingerprint).font(Typo.mono).textSelection(.enabled) }
            LabeledContent("Team key", value: L(format: "epoch %lld · %@", Int64(st.epoch),
                                                         st.recovery ? L("recovery key set") : L("no recovery key")))
            if st.admin, !st.recovery {
                Button("Create a recovery key…") {
                    run("space.recovery", ["server": .string(ref.server), "team": .string(ref.team)]) { r in
                        message = r["recovery_key"]?.stringValue.map { L(format: "Recovery key, to keep somewhere other than this Mac (it will not be shown again): %@", $0) }
                    }
                }.disabled(busy)
            }
        }
        if let s {
            LabeledContent("This Mac", value: L(format: "%@ · keys: %@", s.deviceName, SpaceStatus.keysLabel(s.keys)))
            if let fp = s.fingerprint { LabeledContent("This Mac's fingerprint") { Text(fp).font(Typo.mono).textSelection(.enabled) } }
            LabeledContent("Server") { Text(s.server).textSelection(.enabled) }
        }
        HStack {
            Button("Check connection") { run("space.check", ["server": .string(ref.server), "team": .string(ref.team)]) }
            Spacer()
            Button("Sign out of this server", role: .destructive) { run("space.disconnect", ["server": .string(ref.server)]) }
        }.disabled(busy)
    }

    // MARK: Actions

    func invite(_ ref: TeamRef, email: String = "", ownMac: Bool = false, done: @escaping (String?) -> Void = { _ in }) {
        guard demo == nil else { return }
        if ref.isPeer {
            var p: [String: JSONValue] = ["team": .string(ref.team)]
            if !email.isEmpty { p["invitee"] = .string(email) }
            run("peer.invite", p) { r in
                done(r["link"]?.stringValue)
                if let w = r["warning"]?.stringValue { message = w }
            }
            return
        }
        let method = ownMac ? "space.device.add" : "space.invite"
        run(method, ["server": .string(ref.server), "team": .string(ref.team), "email": .string(email)]) { r in
            let s = space(ref)
            let link = r["link"]?.stringValue ?? r["code"]?.stringValue.flatMap { code in
                r["invitation"]?.stringValue.map { InvitationLink(server: ref.server, invitation: $0, code: code, email: ownMac ? (s?.email ?? "") : email,
                                                                   team: team(ref)?.name, inviter: s?.email).url }
            }
            done(link)
            if ownMac, let link { message = L(format: "Link to open on the other Mac: %@", link) }
        }
    }

    func run(_ method: String, _ params: [String: JSONValue], then: @escaping (JSONValue) -> Void = { _ in }) {
        guard demo == nil else { return }
        busy = true
        message = nil
        Task {
            let r = await model.act(method, params) { message = $0 }
            busy = false
            if let r { then(r) }
            load()
        }
    }

    func load() {
        guard demo == nil else { return }
        Task {
            var d = TeamData()
            if let raw = try? await model.client.call("space.status") {
                d.spaces = (try? raw["spaces"]?.decode([SpaceStatus].self)) ?? []
            }
            AppUpdater.shared.use(servers: d.spaces.map(\.server))
            // Peer-to-peer teams: the pane shows them like those of a space, under a separate server key.
            if let raw = try? await model.client.call("peer.status") {
                d.peer = try? raw.decode(PeerStatus.self)
                if let q = try? await model.client.call("peer.quotas"), let teams = try? q["teams"]?.decode([TeamQuotaTeam].self) {
                    d.quotaShare = Set(teams.filter(\.sharing).map(\.team))
                }
                if let s = try? raw.decode(SpaceStatus.self), !s.teams.isEmpty {
                    d.spaces.append(s)
                    for t in s.teams {
                        let k = TeamRef(server: s.server, team: t.id).key
                        do {
                            d.status[k] = try await model.client.call("peer.team.status", ["team": .string(t.id)]).decode(TeamStatus.self)
                        } catch { d.statusError[k] = "\(error)" }
                        if let r = try? await model.client.call("peer.team.invitations", ["team": .string(t.id)]) {
                            d.invitations[k] = (try? r["invitations"]?.decode([PendingInvitation].self)) ?? []
                        }
                        if let r = try? await model.client.call("peer.account-loans", ["team": .string(t.id)]) {
                            d.accountLoans[t.id] = (try? r["loans"]?.decode([AccountLoanRecord].self)) ?? []
                        }
                    }
                }
            }
            for s in d.spaces where s.server != PeerTeam.server {
                if let r = try? await model.client.call("space.invitations", ["server": .string(s.server)]) {
                    d.received[s.server] = (try? r["invitations"]?.decode([ReceivedInvitation].self)) ?? []
                }
                for t in s.teams {
                    let k = TeamRef(server: s.server, team: t.id).key
                    do {
                        let r = try await model.client.call("space.team.status", ["server": .string(s.server), "team": .string(t.id)])
                        d.status[k] = try r.decode(TeamStatus.self)
                    } catch { d.statusError[k] = "\(error)" }
                    if let r = try? await model.client.call("space.team.invitations", ["server": .string(s.server), "team": .string(t.id)]) {
                        d.invitations[k] = (try? r["invitations"]?.decode([PendingInvitation].self)) ?? []
                    }
                }
            }
            if let b = try? await model.client.call("bus.status"), case .array(let list)? = b["buses"] {
                d.messagesOff = Set(list.compactMap { o in
                    guard let name = o["bus"]?.stringValue, name.hasPrefix("espace-"), o["enabled"]?.boolValue == false else { return nil }
                    return name
                })
            }
            if let st = try? await model.client.call("team.status") {
                d.cardsEnabled = st["settings"]?["enabled"]?.boolValue == true
            }
            if let raw = try? await model.client.call("team.space") { d.cards = try? raw.decode(TeamSpaceView.self) }
            d.loaded = true
            data = d
        }
    }
}

/// "Inviter" row: an address (or, in peer to peer, who it is for, optional), then the link to send, shown only
/// once.
struct InviteRow: View {
    var demoLink: String?
    var peer = false
    let invite: (String, @escaping (String?) -> Void) -> Void
    @State private var email = ""
    @State private var link: String?
    @State private var invited = ""
    @State private var copied = false

    var body: some View {
        HStack {
            if peer {
                TextField("Invite a colleague", text: $email, prompt: Text("For whom (optional, as a reminder)"))
            } else {
                TextField("Invite a colleague", text: $email, prompt: Text("name@example.com"))
            }
            Button("Create link") {
                invited = email
                invite(email) { link = $0; copied = false }
                email = ""
            }.disabled(!peer && !email.contains("@"))
        }
        if let l = link ?? demoLink {
            VStack(alignment: .leading, spacing: 6) {
                Text(peer
                     ? L(format: "Send this link to %@ as a direct message (Slack, Telegram…), never in a shared channel: it is enough to join. It works once, for 7 days, and can be cancelled here. Their Mac joins as soon as they open it, if yours is awake: their arrival shows here, with the name they chose.",
                         invited.isEmpty ? L("your colleague") : invited)
                     : L(format: "Send this link to %@ by direct message (Slack, Telegram…), not by email. It works once, for 7 days. Their Mac joins the team as soon as they open it: yours approves on its own.",
                         invited.isEmpty ? L("your colleague") : invited))
                    .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top) {
                    Text(l).font(Typo.monoSmall).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    Button(copied ? "Copied" : "Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(l, forType: .string)
                        copied = true
                    }
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.10)))
        }
    }
}

/// Peer-to-peer relays: the project's default ones, or a chosen list (a company's relays).
struct PeerRelaysSection: View {
    @EnvironmentObject var model: AppModel
    let status: PeerStatus?
    let demo: Bool
    let reload: () -> Void
    @State private var editing = false
    @State private var draft = ""
    @State private var message: String?

    var body: some View {
        Section {
            if let n = status?.node {
                LabeledContent("Peer-to-peer node", value: n.running ? L(format: "running · %lld Macs reached", Int64(n.connected ?? 0))
                                                                      : (n.available ? L("stopped") : L("missing from this copy of the app")))
                if let e = n.error, !n.running { Text(e).font(Typo.secondary).foregroundStyle(.orange).textSelection(.enabled) }
                ForEach(n.relays ?? [], id: \.id) { r in
                    LabeledContent {
                        Text(r.reserved ? L("slot held") : L("no slot")).foregroundStyle(r.reserved ? Color.secondary : Color.orange)
                    } label: {
                        Text(r.id).font(Typo.monoSmall).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            if editing {
                TextEditor(text: $draft).font(Typo.monoSmall).frame(minHeight: 60)
                HStack {
                    Button("Project relays") { save([]) }
                    Spacer()
                    Button("Cancel") { editing = false }
                    Button("Save") { save(draft.split(whereSeparator: \.isNewline).map(String.init)) }.buttonStyle(.borderedProminent)
                }
            } else {
                HStack {
                    Text((status?.relays ?? []).isEmpty ? L("Project relays (relay.agentcompanion.app)") : L(format: "%lld chosen relays", Int64(status?.relays.count ?? 0)))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                    Spacer()
                    Button("Edit…") { draft = (status?.relays ?? []).joined(separator: "\n"); editing = true }.buttonStyle(.link).disabled(demo)
                }
            }
            if let message { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
        } header: {
            Text("Relays")
        } footer: {
            Text("One address per line, as /dns4/relay.example.com/tcp/443/p2p/<id>. A company can run its own (server/agco-relay). Every member then needs it.")
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    func save(_ list: [String]) {
        Task {
            if await model.act("peer.relays", ["relays": .array(list.map { .string($0) })], onRefused: { message = $0 }) != nil {
                editing = false
                message = nil
                reload()
            }
        }
    }
}

/// Repositories tracked by the "same topic" feature: the team's (an admin picks them) and this Mac's.
struct TeamRepos: View {
    @EnvironmentObject var model: AppModel
    let ref: TeamRef
    let teamName: String
    let cards: TeamSpaceView?
    let admin: Bool
    let demo: Bool
    let reload: () -> Void
    @State private var editing = false
    @State private var draft: [String] = []
    @State private var known: [String] = []
    @State private var message: String?

    var body: some View {
        let repos = cards?.space?.repos ?? []
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Repositories the team follows").font(Typo.secondary).fontWeight(.semibold)
                Spacer()
                if admin, !editing { Button(repos.isEmpty ? "Choose…" : "Edit…") { draft = repos; editing = true }.buttonStyle(.link) }
            }
            if editing {
                TeamRulesEditor(rules: $draft, known: known)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }
                    Button("Save") { save(repos.isEmpty) }.buttonStyle(.borderedProminent).disabled(draft.isEmpty)
                }
            } else if repos.isEmpty {
                Text(admin ? L("None yet: choose the repositories the team follows.") : L("The admin has not chosen the followed repositories yet."))
                    .font(Typo.secondary).foregroundStyle(.secondary)
            } else {
                ForEach(repos, id: \.self) { Text($0).font(Typo.mono).textSelection(.enabled) }
            }
            if let message { Text(message).font(Typo.secondary).foregroundStyle(.red) }
        }
        .task { if !demo, known.isEmpty, let k = try? await model.client.call("team.repos.known") { known = k["repos"]?.stringArray ?? [] } }
    }

    func save(_ creating: Bool) {
        Task {
            let p: [String: JSONValue] = ["name": .string(cards?.space?.name ?? teamName), "repos": .array(draft.map { .string($0) })]
            var params = p
            if !creating, let e = cards?.space?.edition { params["edition"] = .int(Int64(e)) }
            if await model.act(creating ? "team.space.create" : "team.space.update", params, onRefused: { message = $0 }) != nil {
                editing = false
                reload()
            }
        }
    }
}
