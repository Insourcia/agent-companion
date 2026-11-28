import AgtCore
import SwiftUI

/// Données du volet Équipe, lues au démon ou fournies par une capture (`EquipeDemo`).
struct EquipeData {
    var spaces: [EspaceStatus] = []
    var status: [String: TeamStatus] = [:]
    var statusError: [String: String] = [:]
    var invitations: [String: [PendingInvitation]] = [:]
    var received: [String: [ReceivedInvitation]] = [:]
    /// Cartes « même sujet » de l'équipe choisie, si elles tournent sur son bus.
    var cards: TeamSpaceView?
    var cardsEnabled = false
    /// Bus de l'espace coupés (`bus.espace.off`).
    var messagesOff: Set<String> = []
    var loaded = false
}

/// Équipe choisie : un serveur et une équipe de ce serveur.
struct TeamRef: Hashable {
    var server: String
    var team: String
    var key: String { server + " " + team }
    var bus: String { "espace-" + team }
}

/// Réglages › Équipe : une seule entrée pour rejoindre, inviter, régler les fonctions et vérifier la sécurité.
///
/// Sans équipe : le parcours d'arrivée (lien d'invitation, code reçu par e-mail, accord automatique de qui invite),
/// ou la création d'une équipe. Avec une ou plusieurs équipes : la fiche de l'équipe choisie.
struct EquipeView: View {
    @EnvironmentObject var model: AppModel
    var demo: EquipeDemo?

    @State private var data = EquipeData()
    @AppStorage("equipe.choisie") private var chosenKey = ""
    /// L'utilisateur a demandé à rejoindre ou créer une autre équipe.
    @State private var addingTeam = false
    @State private var busy = false
    @State private var message: String?
    @State private var tab: Tab = .membres

    enum Tab: String, CaseIterable { case membres, fonctions, kit, securite }

    var body: some View {
        Group {
            if showsOnboarding {
                EquipeOnboarding(demo: demo, waiting: waitingJoin, canCancel: !allTeams.isEmpty,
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
            // Relecture pendant que le volet est ouvert : invitations qui changent d'état, membres qui arrivent. Pas à
            // chaque événement du démon : chaque relecture interroge le serveur pour chaque équipe.
            guard demo == nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                load()
            }
        }
        .onChange(of: model.pendingInvitationLink, initial: true) { _, l in if l != nil, demo == nil { addingTeam = true } }
        .task(id: waitingJoin?.id) {
            // Arrivée en attente : relire souvent, l'accord de qui invite arrive tout seul.
            guard demo == nil, waitingJoin != nil else { return }
            while !Task.isCancelled, waitingJoin != nil {
                try? await Task.sleep(for: .seconds(5))
                for s in data.spaces { _ = try? await model.client.call("espace.rafraichir", ["serveur": .string(s.server)]) }
                load()
            }
        }
    }

    // MARK: État dérivé

    var allTeams: [(EspaceStatus, EspaceStatus.Team)] { data.spaces.flatMap { s in s.teams.map { (s, $0) } } }

    var selected: TeamRef? {
        let refs = allTeams.map { TeamRef(server: $0.0.server, team: $0.1.id) }
        // Par défaut, une équipe lisible plutôt qu'une ancienne équipe illisible.
        return refs.first { $0.key == chosenKey } ?? refs.first { data.statusError[$0.key] == nil } ?? refs.first
    }

    /// Invitation à laquelle ce Mac a répondu et dont l'accord n'est pas encore arrivé.
    var waitingJoin: ReceivedInvitation? { data.spaces.lazy.compactMap { data.received[$0.server]?.first(where: \.repondu) }.first }

    var showsOnboarding: Bool {
        data.loaded && (allTeams.isEmpty || addingTeam)
    }

    func space(_ ref: TeamRef) -> EspaceStatus? { data.spaces.first { $0.server == ref.server } }
    func team(_ ref: TeamRef) -> EspaceStatus.Team? { space(ref)?.teams.first { $0.id == ref.team } }

    /// Nom montré d'une équipe : avec sa date de création si une autre porte le même nom.
    func label(_ s: EspaceStatus, _ t: EspaceStatus.Team) -> String {
        var out = t.name
        if allTeams.filter({ $0.1.name == t.name }).count > 1 {
            out += " · " + (t.cree.map { L(format: "créée le %@", Format.day($0)) } ?? Espace.host(s.server))
        }
        if data.statusError[TeamRef(server: s.server, team: t.id).key] != nil { out += " · " + L("illisible") }
        return out
    }

    // MARK: Fiche

    @ViewBuilder func teamPage(_ ref: TeamRef) -> some View {
        Form {
            header(ref)
            if let err = data.statusError[ref.key] {
                unreadable(ref, err)
            } else {
                Section {
                    Picker("", selection: $tab) {
                        Text("Membres").tag(Tab.membres)
                        Text("Fonctions").tag(Tab.fonctions)
                        Text("Kit").tag(Tab.kit)
                        Text("Sécurité").tag(Tab.securite)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                switch tab {
                case .membres: members(ref)
                case .fonctions: features(ref)
                case .kit: kit(ref)
                case .securite: security(ref)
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
                    Picker("Équipe", selection: Binding(get: { ref.key }, set: { chosenKey = $0 })) {
                        ForEach(allTeams, id: \.1.id) { s, t in Text(label(s, t)).tag(TeamRef(server: s.server, team: t.id).key) }
                    }
                    .labelsHidden().fixedSize()
                } else {
                    Text(t?.name ?? "").font(Typo.viewTitle)
                }
                Spacer()
                Button("Rejoindre ou créer une équipe…") { addingTeam = true }.buttonStyle(.link)
            }
            if let s {
                Text(L(format: "%@ · connecté en tant que %@ · %@", Espace.host(s.server), s.email,
                       t?.role == "admin" ? L("admin") : L("membre")))
                    .font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder func unreadable(_ ref: TeamRef, _ err: String) -> some View {
        Section("Équipe illisible sur ce Mac") {
            Text(err).font(Typo.secondary).foregroundStyle(.orange).textSelection(.enabled)
            Text("Ancienne équipe, ou ce Mac n'a jamais reçu ses clés. Si elle ne sert plus, la quitter la retire de cette liste.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            Button("Quitter cette équipe", role: .destructive) {
                guard let s = space(ref) else { return }
                run("espace.membre.retirer", ["serveur": .string(ref.server), "equipe": .string(ref.team), "compte": .string(s.accountID)])
            }.disabled(busy)
        }
    }

    // MARK: Membres

    @ViewBuilder func members(_ ref: TeamRef) -> some View {
        let st = data.status[ref.key]
        let admin = st?.admin ?? (team(ref)?.role == "admin")
        Section("Membres") {
            ForEach(Self.people(st), id: \.compte) { p in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.moi ? L(format: "%@ (toi)", p.email) : p.email)
                        Text(p.macs.count == 1 ? p.macs[0] : L(format: "%lld Mac : %@", Int64(p.macs.count), p.macs.joined(separator: ", ")))
                            .font(Typo.secondary).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if p.admin { Text("admin").font(Typo.secondary).foregroundStyle(.secondary) }
                    if admin, !p.moi {
                        Button("Retirer") {
                            run("espace.membre.retirer", ["serveur": .string(ref.server), "equipe": .string(ref.team), "compte": .string(p.compte)])
                        }.disabled(busy)
                    }
                }
            }
            ForEach(st?.a_confirmer ?? [], id: \.id) { dev in
                HStack {
                    Text(L(format: "Autre Mac de ton compte, à ajouter : %@", dev.nom ?? dev.id))
                    Spacer()
                    Button("Créer un lien") { invite(ref, ownMac: true) }.disabled(busy)
                }
            }
            ForEach((data.invitations[ref.key] ?? []).filter { admin || $0.mienne }, id: \.id) { inv in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(inv.mienne ? L("Un autre de mes Mac") : inv.email)
                        Text(Self.invitationLabel(inv)).font(Typo.secondary)
                            .foregroundStyle(inv.statut == .preuve_fausse ? Color.red : Color.secondary)
                    }
                    Spacer()
                    Button("Annuler") {
                        run("espace.invitation.annuler", ["serveur": .string(ref.server), "equipe": .string(ref.team), "invitation": .string(inv.id)])
                    }.disabled(busy)
                }
            }
            if admin { InviteRow(demoLink: demo?.link) { email, done in invite(ref, email: email, done: done) } }
        }
    }

    struct Person { var compte: String; var email: String; var admin: Bool; var moi: Bool; var macs: [String] }

    static func people(_ st: TeamStatus?) -> [Person] {
        var out: [Person] = []
        for d in st?.appareils ?? [] {
            let mac = d.nom ?? d.id
            if let i = out.firstIndex(where: { $0.compte == d.compte }) {
                out[i].macs.append(mac); out[i].admin = out[i].admin || d.admin; out[i].moi = out[i].moi || d.moi
            } else {
                out.append(Person(compte: d.compte, email: d.email ?? d.compte, admin: d.admin, moi: d.moi, macs: [mac]))
            }
        }
        return out.sorted { ($0.moi ? 0 : 1, $0.email) < ($1.moi ? 0 : 1, $1.email) }
    }

    static func invitationLabel(_ inv: PendingInvitation) -> String {
        switch inv.statut {
        case .attente: L(format: "Lien envoyé, valable jusqu'au %@", Format.day(inv.expire))
        case .preuve_ok: L("Entre dans l'équipe…")
        case .preuve_fausse: L("A répondu avec un lien faux : annuler et inviter de nouveau")
        case .secret_absent: L("Accord à donner depuis le Mac qui a invité")
        }
    }

    // MARK: Fonctions

    @ViewBuilder func features(_ ref: TeamRef) -> some View {
        Section("Fonctions de l'équipe") {
            Toggle(isOn: Binding(get: { !data.messagesOff.contains(ref.bus) }, set: { on in
                if on { data.messagesOff.remove(ref.bus) } else { data.messagesOff.insert(ref.bus) }
                run("bus.enable", ["bus": .string(ref.bus), "enabled": .bool(on)])
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Messages entre sessions")
                    Text("Tes sessions écrivent à celles des collègues et reçoivent leurs réponses. Vue Fils du bus.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: Binding(get: { data.cardsEnabled }, set: { on in
                data.cardsEnabled = on
                run("team.set", ["enabled": .bool(on), "bus": .string(ref.bus)])
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Même sujet")
                    Text("Prévient quand un collègue travaille déjà sur le même sujet. Chaque session des dépôts suivis publie une carte (dépôt, branche, titre, résumé masqué), jamais le transcript.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            if data.cardsEnabled {
                EquipeRepos(ref: ref, teamName: team(ref)?.name ?? "", cards: data.cards, admin: data.status[ref.key]?.admin ?? false, demo: demo != nil) { load() }
            }
            Text("Salles et envois de session passent aussi par l'équipe, sans réglage.")
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    // MARK: Kit

    @ViewBuilder func kit(_ ref: TeamRef) -> some View {
        if demo != nil {
            Section("Kit de l'équipe") {
                Text("Aucun kit publié. Publier un dossier : kit.json, CLAUDE.md, settings.json, plugins/<nom>/.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
        } else {
            Section("Kit de l'équipe") { KitSection(server: ref.server, team: ref.team) }
        }
    }

    // MARK: Sécurité

    @ViewBuilder func security(_ ref: TeamRef) -> some View {
        let st = data.status[ref.key], s = space(ref)
        Section {
            securityRows(ref, st, s)
        } footer: {
            Text("Tout ce qui passe par l'équipe est chiffré par les Mac : le serveur voit qui écrit, quand et combien, jamais quoi.")
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder func securityRows(_ ref: TeamRef, _ st: TeamStatus?, _ s: EspaceStatus?) -> some View {
        if let st {
            LabeledContent("Empreinte de l'équipe") { Text(st.empreinte_equipe).font(Typo.mono).textSelection(.enabled) }
            LabeledContent("Clé de l'équipe", value: L(format: "époque %lld · %@", Int64(st.epoque),
                                                         st.secours ? L("clé de secours en place") : L("sans clé de secours")))
            if st.admin, !st.secours {
                Button("Créer une clé de secours…") {
                    run("espace.secours", ["serveur": .string(ref.server), "equipe": .string(ref.team)]) { r in
                        message = r["cle_secours"]?.stringValue.map { L(format: "Clé de secours, à ranger hors de ce Mac (elle ne sera plus affichée) : %@", $0) }
                    }
                }.disabled(busy)
            }
        }
        if let s {
            LabeledContent("Ce Mac", value: L(format: "%@ · clés : %@", s.deviceName, EspaceStatus.keysLabel(s.cles)))
            if let fp = s.empreinte { LabeledContent("Empreinte de ce Mac") { Text(fp).font(Typo.mono).textSelection(.enabled) } }
            LabeledContent("Serveur") { Text(s.server).textSelection(.enabled) }
        }
        HStack {
            Button("Vérifier la connexion") { run("espace.verifier", ["serveur": .string(ref.server), "equipe": .string(ref.team)]) }
            Spacer()
            Button("Se déconnecter de ce serveur", role: .destructive) { run("espace.deconnecter", ["serveur": .string(ref.server)]) }
        }.disabled(busy)
    }

    // MARK: Actions

    func invite(_ ref: TeamRef, email: String = "", ownMac: Bool = false, done: @escaping (String?) -> Void = { _ in }) {
        guard demo == nil else { return }
        let method = ownMac ? "espace.appareil.ajouter" : "espace.inviter"
        run(method, ["serveur": .string(ref.server), "equipe": .string(ref.team), "email": .string(email)]) { r in
            let s = space(ref)
            let link = r["lien"]?.stringValue ?? r["code"]?.stringValue.flatMap { code in
                r["invitation"]?.stringValue.map { InvitationLink(server: ref.server, invitation: $0, code: code, email: ownMac ? (s?.email ?? "") : email,
                                                                   team: team(ref)?.name, inviter: s?.email).url }
            }
            done(link)
            if ownMac, let link { message = L(format: "Lien à ouvrir sur l'autre Mac : %@", link) }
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
            var d = EquipeData()
            if let raw = try? await model.client.call("espace.status") {
                d.spaces = (try? raw["espaces"]?.decode([EspaceStatus].self)) ?? []
            }
            AppUpdater.shared.use(servers: d.spaces.map(\.server))
            for s in d.spaces {
                if let r = try? await model.client.call("espace.invitations", ["serveur": .string(s.server)]) {
                    d.received[s.server] = (try? r["invitations"]?.decode([ReceivedInvitation].self)) ?? []
                }
                for t in s.teams {
                    let k = TeamRef(server: s.server, team: t.id).key
                    do {
                        let r = try await model.client.call("espace.equipe.etat", ["serveur": .string(s.server), "equipe": .string(t.id)])
                        d.status[k] = try r.decode(TeamStatus.self)
                    } catch { d.statusError[k] = "\(error)" }
                    if let r = try? await model.client.call("espace.equipe.invitations", ["serveur": .string(s.server), "equipe": .string(t.id)]) {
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

/// Ligne « Inviter » : une adresse, puis le lien à envoyer, montré une seule fois.
struct InviteRow: View {
    var demoLink: String?
    let invite: (String, @escaping (String?) -> Void) -> Void
    @State private var email = ""
    @State private var link: String?
    @State private var invited = ""
    @State private var copied = false

    var body: some View {
        HStack {
            TextField("Inviter un collègue", text: $email, prompt: Text("prenom@exemple.fr"))
            Button("Créer le lien") {
                invited = email
                invite(email) { link = $0; copied = false }
                email = ""
            }.disabled(!email.contains("@"))
        }
        if let l = link ?? demoLink {
            VStack(alignment: .leading, spacing: 6) {
                Text(L(format: "Envoie ce lien à %@ par message direct (Slack, Telegram…), pas par e-mail. Il sert une fois, pendant 7 jours. Son Mac entre dans l'équipe dès qu'il l'ouvre : le tien donne l'accord tout seul.",
                       invited.isEmpty ? L("ton collègue") : invited))
                    .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top) {
                    Text(l).font(Typo.monoSmall).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    Button(copied ? "Copié" : "Copier le lien") {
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

/// Dépôts suivis par la fonction « même sujet » : ceux de l'équipe (un admin les choisit) et ceux de ce Mac.
struct EquipeRepos: View {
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
                Text("Dépôts suivis par l'équipe").font(Typo.secondary).fontWeight(.semibold)
                Spacer()
                if admin, !editing { Button(repos.isEmpty ? "Choisir…" : "Modifier…") { draft = repos; editing = true }.buttonStyle(.link) }
            }
            if editing {
                TeamRulesEditor(rules: $draft, known: known)
                HStack {
                    Spacer()
                    Button("Annuler") { editing = false }
                    Button("Enregistrer") { save(repos.isEmpty) }.buttonStyle(.borderedProminent).disabled(draft.isEmpty)
                }
            } else if repos.isEmpty {
                Text(admin ? L("Aucun encore : choisis les dépôts que l'équipe suit.") : L("L'admin n'a pas encore choisi les dépôts suivis."))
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
