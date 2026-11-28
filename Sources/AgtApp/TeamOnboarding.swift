import AgtCore
import SwiftUI

/// Joining a team: paste the invitation link, enter the code received by email, then wait for the approval, which
/// the inviter's Mac gives on its own. Or create a team on a server.
///
/// Peer to peer, without a server: the link is enough. You pick your name, the Mac pairs with the inviter's and
/// receives the team registry. Creating a team only asks for its name and yours.
struct TeamOnboarding: View {
    @EnvironmentObject var model: AppModel
    var demo: TeamDemo?
    var waiting: ReceivedInvitation?
    var canCancel = false
    let cancel: () -> Void
    let done: () -> Void

    enum Mode { case join, create }
    /// Where the created team lives: on the Macs (peer to peer) or on a team server (space).
    enum Where { case peer, server }

    @State private var mode: Mode?
    @State private var linkText = ""
    @State private var server = ""
    @State private var email = ""
    @State private var code = ""
    @State private var codeSent = false
    @State private var teamName = ""
    @State private var myName = NSFullUserName()
    @State private var place: Where = .peer
    @State private var busy = false
    @State private var message: String?

    var link: InvitationLink? { InvitationLink(text: linkText) }
    var peerLink: PeerInvitationLink? { PeerInvitationLink(text: linkText) }

    var body: some View {
        Form {
            Section {
                Text("A team connects your sessions to your colleagues' sessions: messages between sessions, “same topic”, rooms, session sends and a shared kit. Everything is encrypted by the Macs.")
                    .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let waiting {
                waitingSection(waiting)
            } else {
                cardsChoice
                if mode == .join { steps; Section { joinRows } }
                if mode == .create { Section(L("Create a team")) { createRows } }
            }
            if let message { Section { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) } }
            if canCancel { Section { HStack { Spacer(); Button("Back to my teams") { cancel() } } } }
        }
        .formStyle(.grouped)
        .onAppear { takePendingLink() }
        .onChange(of: model.pendingInvitationLink) { _, _ in takePendingLink() }
        .onAppear {
            guard let demo else { return }
            linkText = demo.pastedLink ?? ""
            codeSent = demo.codeSent
            mode = demo.mode
        }
    }

    // MARK: Cards

    var cardsChoice: some View {
        Section {
            HStack(spacing: 12) {
                choiceCard(.join, "envelope.open.fill", L("I received an invitation link"),
                           L("A colleague sent you an agentcompanion://… link by message."))
                choiceCard(.create, "plus.circle.fill", L("Create a team"),
                           L("No server: your Mac keeps the team registry, colleagues join with a link."))
            }
            .padding(.vertical, 4)
        }
    }

    func choiceCard(_ m: Mode, _ icon: String, _ title: String, _ text: String) -> some View {
        Button { mode = m } label: {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon).font(.system(size: 22)).foregroundStyle(Color.accentColor)
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(text).font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(mode == m ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(mode == m ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: mode == m ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Joining steps: link, code received by email, approval.
    var steps: some View {
        let current = peerLink != nil ? 1 : (link == nil ? 0 : (codeSent ? 1 : 0))
        let titles = peerLink != nil || link == nil ? [L("Link"), L("Your name"), L("Joining the team")]
                                                    : [L("Link"), L("Code received by email"), L("Inviter's approval")]
        return Section {
            HStack(spacing: 0) {
                ForEach(Array(titles.enumerated()), id: \.offset) { i, title in
                    HStack(spacing: 6) {
                        ZStack {
                            Circle().fill(i < current ? Color.green : (i == current ? Color.accentColor : Color.primary.opacity(0.12)))
                                .frame(width: 20, height: 20)
                            if i < current { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white) }
                            else { Text("\(i + 1)").font(.system(size: 11, weight: .semibold)).foregroundStyle(i == current ? .white : .secondary) }
                        }
                        Text(title).font(Typo.secondary).foregroundStyle(i <= current ? .primary : .secondary)
                    }
                    if i < 2 { Rectangle().fill(Color.primary.opacity(0.15)).frame(height: 1).padding(.horizontal, 8) }
                }
            }
        }
    }

    // MARK: Join

    @ViewBuilder var joinRows: some View {
            TextField("Invitation link", text: $linkText, prompt: Text("agentcompanion://rejoindre?…"))
                .disabled(codeSent || busy)
            if let l = peerLink {
                peerJoinRows(l)
            } else if let l = link {
                LabeledContent("Team", value: l.team ?? "?")
                LabeledContent("Invited by", value: l.inviter ?? "?")
                LabeledContent("Your address", value: l.email)
                LabeledContent("Server", value: Space.host(l.server))
                if codeSent {
                    TextField("Code received by email", text: $code, prompt: Text("6 digits"))
                    Text(L(format: "A 6-digit code was just sent to %@ (check spam too). It expires in 10 minutes.", l.email))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                    HStack {
                        Button("Join the team") { join(l) }
                            .buttonStyle(.borderedProminent).disabled(busy || code.filter(\.isNumber).count < 6)
                        Button("Send a new code") { askCode(l.server, l.email) }.disabled(busy)
                    }
                } else {
                    Button("Get the code by email") { askCode(l.server, l.email) }
                        .buttonStyle(.borderedProminent).disabled(busy)
                }
            } else if !linkText.isEmpty {
                Text("This text does not contain a complete invitation link. Copy the whole message you received.")
                    .font(Typo.secondary).foregroundStyle(.orange)
            } else {
                Text("Paste the link you received by message. It holds everything else: the server, the team and your address.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
    }

    @ViewBuilder func peerJoinRows(_ l: PeerInvitationLink) -> some View {
        LabeledContent("Team", value: l.team ?? "?")
        LabeledContent("Invited by", value: l.inviter ?? "?")
        LabeledContent("Valid until", value: Format.day(l.expire))
        if l.expired() {
            Text("This link has expired. Ask whoever invited you for a new one.").font(Typo.secondary).foregroundStyle(.orange)
        } else {
            TextField("Your name", text: $myName, prompt: Text("First Last"))
            Text("This is the name your colleagues will see, and the person who invited you sees it when you arrive.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            HStack {
                Button("Join the team") { joinPeer(l) }
                    .buttonStyle(.borderedProminent).disabled(busy || SpaceCode.normalizedName(myName) == nil)
                if busy {
                    ProgressView().controlSize(.small)
                    Text(L(format: "Connecting to %@'s Mac…", l.inviter ?? L("the inviter"))).font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            Text("The inviter's Mac must be awake. Your Mac reaches it directly or through a relay, which sees none of the content.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    func waitingSection(_ inv: ReceivedInvitation) -> some View {
        Section(L(format: "Team “%@”", inv.name)) {
            HStack(alignment: .top, spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Request sent, approval comes on its own")
                    Text("The Mac of whoever invited you checks your answer and lets you in as soon as it is on, usually within a minute. Nothing else to do here.")
                        .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Create

    @ViewBuilder var createRows: some View {
        Picker("Where", selection: $place) {
            Text("No server (peer to peer)").tag(Where.peer)
            Text("On a team server").tag(Where.server)
        }
        .pickerStyle(.segmented).disabled(codeSent)
        if place == .peer { peerCreateRows } else { serverCreateRows }
    }

    @ViewBuilder var peerCreateRows: some View {
        TextField("Team name", text: $teamName, prompt: Text("Acme"))
        TextField("Your name", text: $myName, prompt: Text("First Last"))
        Button("Create team") {
            act("peer.team.create", ["name": .string(teamName), "me": .string(myName)]) { _ in done() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(busy || SpaceCode.normalizedName(teamName) == nil || SpaceCode.normalizedName(myName) == nil)
        Text("Your Mac keeps the team's signed registry and copies it to every member. A project relay connects Macs that can't reach each other directly, without seeing any content.")
            .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder var serverCreateRows: some View {
        TextField("Server address", text: $server, prompt: Text("https://team.example.ts.net")).disabled(codeSent)
        TextField("Your email", text: $email, prompt: Text("name@example.com")).disabled(codeSent)
        TextField("Team name", text: $teamName, prompt: Text("Acme"))
        if codeSent {
            TextField("Code received by email", text: $code, prompt: Text("6 digits"))
            Button("Create team") { create() }
                .buttonStyle(.borderedProminent).disabled(busy || code.filter(\.isNumber).count < 6 || teamName.isEmpty)
        } else {
            Button("Get the code by email") { askCode(server, email) }
                .disabled(busy || server.isEmpty || !email.contains("@") || teamName.isEmpty)
        }
        Text("The server is deployed from the repository's deploy/ folder. Sign-up is by invitation: only its owner can create the first team.")
            .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Actions

    /// Link arriving through a click: it fills the field, the user only has to request the code.
    func takePendingLink() {
        guard demo == nil, let l = model.pendingInvitationLink else { return }
        model.pendingInvitationLink = nil
        mode = .join
        linkText = l
        codeSent = false
        code = ""
    }

    func askCode(_ server: String, _ email: String) {
        act("space.code", ["server": .string(server), "email": .string(email)]) { _ in codeSent = true }
    }

    /// Sign-in with the code, then reply to the invitation with the link's secret: nothing more is asked after that.
    func join(_ l: InvitationLink) {
        act("space.connect", ["server": .string(l.server), "email": .string(l.email), "code": .string(code)]) { _ in
            act("space.join", ["server": .string(l.server), "invitation": .string(l.invitation), "code": .string(l.code)]) { _ in
                linkText = ""; code = ""; codeSent = false
                done()
            }
        }
    }

    /// Joining without a server: a single call, which lasts as long as pairing with the inviter's Mac.
    func joinPeer(_ l: PeerInvitationLink) {
        act("peer.join", ["link": .string(l.url), "name": .string(myName)]) { _ in
            linkText = ""
            done()
        }
    }

    func create() {
        act("space.connect", ["server": .string(server), "email": .string(email), "code": .string(code)]) { r in
            let s = r["server"]?.stringValue ?? server
            act("space.team.create", ["server": .string(s), "name": .string(teamName)]) { _ in
                code = ""; codeSent = false
                done()
            }
        }
    }

    func act(_ method: String, _ params: [String: JSONValue], then: @escaping (JSONValue) -> Void) {
        guard demo == nil else { return }
        busy = true
        message = nil
        Task {
            let r = await model.act(method, params) { message = $0 }
            busy = false
            if let r { then(r) }
        }
    }
}

/// Sample states of the Team pane, for snapshots (`vue:equipe-demo:<état>-<disposition>`). No real data.
struct TeamDemo {
    var data = TeamData()
    var pastedLink: String?
    var codeSent = false
    var mode: TeamOnboarding.Mode?
    var link: String?
    var tab: TeamView.Tab?

    static let server = "https://equipe.acme.ts.net"
    static let team = "e_demo_acme"
    static let sampleLink = InvitationLink(server: server, invitation: "i_k3v9q2", code: "KQ7M-4TZP-9XWD-B2NH-6RCF-JY3A-V8",
                                           email: "camille@acme.fr", team: "Acme", inviter: "sacha@acme.fr").url

    static func space(teams: [SpaceStatus.Team]) -> SpaceStatus {
        SpaceStatus(server: server, email: "sacha@acme.fr", accountID: "c_sacha", deviceName: "MacBook Pro de Sacha",
                     natsURL: "wss://equipe.acme.ts.net:8443", teams: teams, canCreateTeam: true, refreshedAt: nil,
                     token_present: true, keys: "enclave", fingerprint: "KN72-FNH3-CQ6M-TMDJ")
    }

    /// AgtCore types have no public initializer: the sample goes through their JSON form.
    static func make<T: Decodable>(_ o: Any) -> T {
        try! JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: o))
    }

    static func device(_ id: String, _ acc: String, _ mail: String, _ name: String, admin: Bool, me: Bool, _ fp: String) -> [String: Any] {
        ["id": id, "account": acc, "email": mail, "name": name, "admin": admin, "is_me": me, "fingerprint": fp]
    }

    static func status(admin: Bool) -> TeamStatus {
        make(["team": team, "epoch": 2, "team_fingerprint": "PZ4E-93K9-3AMB-KR1X", "readable": [1, 2], "recovery": false, "admin": admin,
              "devices": [device("a1", "c_sacha", "sacha@acme.fr", "MacBook Pro de Sacha", admin: true, me: admin, "KN72-FNH3-CQ6M-TMDJ"),
                            device("a2", "c_sacha", "sacha@acme.fr", "Mac mini", admin: true, me: false, "7QHD-2MXA-PL0V-3KTE"),
                            device("a3", "c_victor", "victor@acme.fr", "MacBook Air de Victor", admin: false, me: !admin, "W4RB-H8NZ-1CJQ-YT6S")],
              "to_confirm": [], "refused_keys": [], "removed": []] as [String: Any])
    }

    static func cards() -> TeamSpaceView {
        var v = TeamSpaceView(state: "pret", bucket: "cartes", me: .init(enabled: true, name: "Sacha", status: "actif", published: 4, localRules: [], rules: ["gitlab.com/acme"]))
        v.space = TeamSpace(name: "Acme", repos: ["gitlab.com/acme", "github.com/acme/site"], by: "sacha", at: 1_795_460_966_324)
        return v
    }

    static func state(_ name: String) -> TeamDemo {
        var d = TeamDemo()
        let key = TeamRef(server: server, team: team).key
        let acme = SpaceStatus.Team(id: team, name: "Acme", role: "admin", created: 1_795_460_966_324)
        switch name {
        case "accueil":
            d.data.loaded = true
        case "lien":
            d.data.loaded = true
            d.pastedLink = sampleLink; d.mode = .join
        case "code":
            d.data.loaded = true
            d.pastedLink = sampleLink; d.codeSent = true; d.mode = .join
        case "attente":
            d.data.spaces = [space(teams: [])]
            d.data.received[server] = [make(["id": "i_k3v9q2", "team": team, "name": "Acme", "responded": true] as [String: Any])]
            d.data.loaded = true
        case "creer":
            d.data.loaded = true
            d.mode = .create
        case "admin", "admin-securite", "admin-fonctions":
            d.data.spaces = [space(teams: [acme])]
            d.data.status[key] = status(admin: true)
            d.data.invitations[key] = [make(["id": "i_k3v9q2", "email": "camille@acme.fr", "expire": 1_796_100_000_000, "status": "pending", "is_mine": false] as [String: Any])]
            d.data.cards = cards(); d.data.cardsEnabled = true
            d.data.loaded = true
            d.link = sampleLink
            if name == "admin-securite" { d.tab = .security }
            if name == "admin-fonctions" { d.tab = .features }
        case "membre":
            var s = space(teams: [SpaceStatus.Team(id: team, name: "Acme", role: "membre", created: 1_795_460_966_324)])
            s.email = "victor@acme.fr"
            d.data.spaces = [s]
            d.data.status[key] = status(admin: false)
            d.data.cards = cards(); d.data.cardsEnabled = true
            d.data.loaded = true
        default: // several: two teams with the same name, one of them an old unreadable one
            let old = SpaceStatus.Team(id: "e_demo_old", name: "Acme", role: "admin", created: 1_795_200_000_000)
            d.data.spaces = [space(teams: [old, acme])]
            d.data.status[key] = status(admin: true)
            d.data.statusError[TeamRef(server: server, team: "e_demo_old").key] = "registre : entrée 1 : corps illisible"
            d.data.cards = cards(); d.data.cardsEnabled = true
            d.data.loaded = true
        }
        return d
    }
}
