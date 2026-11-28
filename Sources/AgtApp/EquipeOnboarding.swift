import AgtCore
import SwiftUI

/// Arrivée dans une équipe : coller le lien d'invitation, saisir le code reçu par e-mail, puis attendre l'accord, que
/// le Mac de qui invite donne tout seul. Ou créer une équipe sur un serveur.
///
/// En pair à pair, sans serveur : le lien suffit. On choisit son nom, le Mac s'apparie avec celui de qui invite et
/// reçoit le registre de l'équipe. Créer une équipe ne demande que son nom et le sien.
struct EquipeOnboarding: View {
    @EnvironmentObject var model: AppModel
    var demo: EquipeDemo?
    var waiting: ReceivedInvitation?
    var canCancel = false
    let cancel: () -> Void
    let done: () -> Void

    enum Mode { case rejoindre, creer }
    /// Où vit l'équipe créée : sur les Mac (pair à pair) ou sur un serveur d'équipe (espace).
    enum Where { case pair, serveur }

    @State private var mode: Mode?
    @State private var linkText = ""
    @State private var server = ""
    @State private var email = ""
    @State private var code = ""
    @State private var codeSent = false
    @State private var teamName = ""
    @State private var myName = NSFullUserName()
    @State private var place: Where = .pair
    @State private var busy = false
    @State private var message: String?

    var link: InvitationLink? { InvitationLink(text: linkText) }
    var pairLink: PairInvitationLink? { PairInvitationLink(text: linkText) }

    var body: some View {
        Form {
            Section {
                Text("Une équipe relie tes sessions à celles de tes collègues : messages entre sessions, « même sujet », salles, envois de session et kit commun. Tout y passe chiffré par les Mac.")
                    .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let waiting {
                waitingSection(waiting)
            } else {
                cardsChoice
                if mode == .rejoindre { steps; Section { joinRows } }
                if mode == .creer { Section(L("Créer une équipe")) { createRows } }
            }
            if let message { Section { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) } }
            if canCancel { Section { HStack { Spacer(); Button("Retour à mes équipes") { cancel() } } } }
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

    // MARK: Cartes

    var cardsChoice: some View {
        Section {
            HStack(spacing: 12) {
                choiceCard(.rejoindre, "envelope.open.fill", L("J'ai reçu un lien d'invitation"),
                           L("Un collègue t'a envoyé un lien agentcompanion://… par message."))
                choiceCard(.creer, "plus.circle.fill", L("Créer une équipe"),
                           L("Sans serveur : ton Mac tient le registre de l'équipe, tes collègues arrivent par un lien."))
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

    /// Étapes de l'arrivée : lien, code reçu par e-mail, accord.
    var steps: some View {
        let current = pairLink != nil ? 1 : (link == nil ? 0 : (codeSent ? 1 : 0))
        let titles = pairLink != nil || link == nil ? [L("Lien"), L("Ton nom"), L("Entrée dans l'équipe")]
                                                    : [L("Lien"), L("Code reçu par e-mail"), L("Accord de qui invite")]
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

    // MARK: Rejoindre

    @ViewBuilder var joinRows: some View {
            TextField("Lien d'invitation", text: $linkText, prompt: Text("agentcompanion://rejoindre?…"))
                .disabled(codeSent || busy)
            if let l = pairLink {
                pairJoinRows(l)
            } else if let l = link {
                LabeledContent("Équipe", value: l.team ?? "?")
                LabeledContent("Invité par", value: l.inviter ?? "?")
                LabeledContent("Ton adresse", value: l.email)
                LabeledContent("Serveur", value: Espace.host(l.server))
                if codeSent {
                    TextField("Code reçu par e-mail", text: $code, prompt: Text("6 chiffres"))
                    Text(L(format: "Un code à 6 chiffres vient de partir vers %@ (pense aux indésirables). Il expire dans 10 minutes.", l.email))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                    HStack {
                        Button("Rejoindre l'équipe") { join(l) }
                            .buttonStyle(.borderedProminent).disabled(busy || code.filter(\.isNumber).count < 6)
                        Button("Renvoyer un code") { askCode(l.server, l.email) }.disabled(busy)
                    }
                } else {
                    Button("Recevoir le code par e-mail") { askCode(l.server, l.email) }
                        .buttonStyle(.borderedProminent).disabled(busy)
                }
            } else if !linkText.isEmpty {
                Text("Ce texte ne contient pas de lien d'invitation complet. Recopie tout le message reçu.")
                    .font(Typo.secondary).foregroundStyle(.orange)
            } else {
                Text("Colle ici le lien reçu par message. Il contient tout le reste : le serveur, l'équipe et ton adresse.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
    }

    @ViewBuilder func pairJoinRows(_ l: PairInvitationLink) -> some View {
        LabeledContent("Équipe", value: l.team ?? "?")
        LabeledContent("Invité par", value: l.inviter ?? "?")
        LabeledContent("Valable jusqu'au", value: Format.day(l.expire))
        if l.expired() {
            Text("Ce lien a expiré. Demande un nouveau lien à qui t'a invité.").font(Typo.secondary).foregroundStyle(.orange)
        } else {
            TextField("Ton nom", text: $myName, prompt: Text("Prénom Nom"))
            Text("C'est le nom que verront tes collègues, et qui invite le voit à ton arrivée.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            HStack {
                Button("Rejoindre l'équipe") { joinPair(l) }
                    .buttonStyle(.borderedProminent).disabled(busy || EspaceCode.normalizedName(myName) == nil)
                if busy {
                    ProgressView().controlSize(.small)
                    Text(L(format: "Connexion au Mac de %@…", l.inviter ?? L("qui invite"))).font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            Text("Le Mac de qui invite doit être allumé. Ton Mac le joint directement ou par un relais, qui ne voit rien du contenu.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    func waitingSection(_ inv: ReceivedInvitation) -> some View {
        Section(L(format: "Équipe « %@ »", inv.nom)) {
            HStack(alignment: .top, spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Demande envoyée, l'accord arrive tout seul")
                    Text("Le Mac de qui t'a invité vérifie ta réponse et te fait entrer dès qu'il est allumé, en général en moins d'une minute. Rien d'autre à faire ici.")
                        .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Créer

    @ViewBuilder var createRows: some View {
        Picker("Où", selection: $place) {
            Text("Sans serveur (pair à pair)").tag(Where.pair)
            Text("Sur un serveur d'équipe").tag(Where.serveur)
        }
        .pickerStyle(.segmented).disabled(codeSent)
        if place == .pair { pairCreateRows } else { serverCreateRows }
    }

    @ViewBuilder var pairCreateRows: some View {
        TextField("Nom de l'équipe", text: $teamName, prompt: Text("Acme"))
        TextField("Ton nom", text: $myName, prompt: Text("Prénom Nom"))
        Button("Créer l'équipe") {
            act("pair.equipe.creer", ["nom": .string(teamName), "moi": .string(myName)]) { _ in done() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(busy || EspaceCode.normalizedName(teamName) == nil || EspaceCode.normalizedName(myName) == nil)
        Text("Ton Mac garde le registre signé de l'équipe et le copie chez chaque membre. Un relais du projet met les Mac en contact quand ils ne se joignent pas en direct, sans rien voir du contenu.")
            .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder var serverCreateRows: some View {
        TextField("Adresse du serveur", text: $server, prompt: Text("https://equipe.exemple.ts.net")).disabled(codeSent)
        TextField("Ton e-mail", text: $email, prompt: Text("prenom@exemple.fr")).disabled(codeSent)
        TextField("Nom de l'équipe", text: $teamName, prompt: Text("Acme"))
        if codeSent {
            TextField("Code reçu par e-mail", text: $code, prompt: Text("6 chiffres"))
            Button("Créer l'équipe") { create() }
                .buttonStyle(.borderedProminent).disabled(busy || code.filter(\.isNumber).count < 6 || teamName.isEmpty)
        } else {
            Button("Recevoir le code par e-mail") { askCode(server, email) }
                .disabled(busy || server.isEmpty || !email.contains("@") || teamName.isEmpty)
        }
        Text("Le serveur se déploie avec le dossier deploy/ du dépôt. Les inscriptions y sont sur invitation : seul son propriétaire peut créer la première équipe.")
            .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Actions

    /// Lien arrivé par un clic : il remplit le champ, l'utilisateur n'a plus qu'à demander le code.
    func takePendingLink() {
        guard demo == nil, let l = model.pendingInvitationLink else { return }
        model.pendingInvitationLink = nil
        mode = .rejoindre
        linkText = l
        codeSent = false
        code = ""
    }

    func askCode(_ server: String, _ email: String) {
        act("espace.code", ["serveur": .string(server), "email": .string(email)]) { _ in codeSent = true }
    }

    /// Connexion par le code, puis réponse à l'invitation avec le secret du lien : la suite ne demande plus rien.
    func join(_ l: InvitationLink) {
        act("espace.connecter", ["serveur": .string(l.server), "email": .string(l.email), "code": .string(code)]) { _ in
            act("espace.rejoindre", ["serveur": .string(l.server), "invitation": .string(l.invitation), "code": .string(l.code)]) { _ in
                linkText = ""; code = ""; codeSent = false
                done()
            }
        }
    }

    /// Arrivée sans serveur : un seul appel, qui dure le temps de l'appariement avec le Mac de qui invite.
    func joinPair(_ l: PairInvitationLink) {
        act("pair.rejoindre", ["lien": .string(l.url), "nom": .string(myName)]) { _ in
            linkText = ""
            done()
        }
    }

    func create() {
        act("espace.connecter", ["serveur": .string(server), "email": .string(email), "code": .string(code)]) { r in
            let s = r["server"]?.stringValue ?? server
            act("espace.equipe.creer", ["serveur": .string(s), "nom": .string(teamName)]) { _ in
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

/// États d'exemple du volet Équipe, pour les captures (`vue:equipe-demo:<état>-<disposition>`). Aucune donnée réelle.
struct EquipeDemo {
    var data = EquipeData()
    var pastedLink: String?
    var codeSent = false
    var mode: EquipeOnboarding.Mode?
    var link: String?
    var tab: EquipeView.Tab?

    static let server = "https://equipe.acme.ts.net"
    static let team = "e_demo_acme"
    static let sampleLink = InvitationLink(server: server, invitation: "i_k3v9q2", code: "KQ7M-4TZP-9XWD-B2NH-6RCF-JY3A-V8",
                                           email: "camille@acme.fr", team: "Acme", inviter: "sacha@acme.fr").url

    static func space(teams: [EspaceStatus.Team]) -> EspaceStatus {
        EspaceStatus(server: server, email: "sacha@acme.fr", accountID: "c_sacha", deviceName: "MacBook Pro de Sacha",
                     natsURL: "wss://equipe.acme.ts.net:8443", teams: teams, canCreateTeam: true, refreshedAt: nil,
                     jeton_present: true, cles: "enclave", empreinte: "KN72-FNH3-CQ6M-TMDJ")
    }

    /// Les types d'AgtCore n'ont pas d'initialiseur public : l'exemple passe par leur forme JSON.
    static func make<T: Decodable>(_ o: Any) -> T {
        try! JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: o))
    }

    static func device(_ id: String, _ acc: String, _ mail: String, _ name: String, admin: Bool, me: Bool, _ fp: String) -> [String: Any] {
        ["id": id, "compte": acc, "email": mail, "nom": name, "admin": admin, "moi": me, "empreinte": fp]
    }

    static func status(admin: Bool) -> TeamStatus {
        make(["equipe": team, "epoque": 2, "empreinte_equipe": "PZ4E-93K9-3AMB-KR1X", "lisibles": [1, 2], "secours": false, "admin": admin,
              "appareils": [device("a1", "c_sacha", "sacha@acme.fr", "MacBook Pro de Sacha", admin: true, me: admin, "KN72-FNH3-CQ6M-TMDJ"),
                            device("a2", "c_sacha", "sacha@acme.fr", "Mac mini", admin: true, me: false, "7QHD-2MXA-PL0V-3KTE"),
                            device("a3", "c_victor", "victor@acme.fr", "MacBook Air de Victor", admin: false, me: !admin, "W4RB-H8NZ-1CJQ-YT6S")],
              "a_confirmer": [], "cles_refusees": [], "retires": []] as [String: Any])
    }

    static func cards() -> TeamSpaceView {
        var v = TeamSpaceView(state: "pret", bucket: "cartes", me: .init(enabled: true, name: "Sacha", status: "actif", published: 4, localRules: [], rules: ["gitlab.com/acme"]))
        v.space = TeamSpace(name: "Acme", repos: ["gitlab.com/acme", "github.com/acme/site"], by: "sacha", at: 1_795_460_966_324)
        return v
    }

    static func state(_ name: String) -> EquipeDemo {
        var d = EquipeDemo()
        let key = TeamRef(server: server, team: team).key
        let acme = EspaceStatus.Team(id: team, name: "Acme", role: "admin", cree: 1_795_460_966_324)
        switch name {
        case "accueil":
            d.data.loaded = true
        case "lien":
            d.data.loaded = true
            d.pastedLink = sampleLink; d.mode = .rejoindre
        case "code":
            d.data.loaded = true
            d.pastedLink = sampleLink; d.codeSent = true; d.mode = .rejoindre
        case "attente":
            d.data.spaces = [space(teams: [])]
            d.data.received[server] = [make(["id": "i_k3v9q2", "equipe": team, "nom": "Acme", "repondu": true] as [String: Any])]
            d.data.loaded = true
        case "creer":
            d.data.loaded = true
            d.mode = .creer
        case "admin", "admin-securite", "admin-fonctions":
            d.data.spaces = [space(teams: [acme])]
            d.data.status[key] = status(admin: true)
            d.data.invitations[key] = [make(["id": "i_k3v9q2", "email": "camille@acme.fr", "expire": 1_796_100_000_000, "statut": "attente", "mienne": false] as [String: Any])]
            d.data.cards = cards(); d.data.cardsEnabled = true
            d.data.loaded = true
            d.link = sampleLink
            if name == "admin-securite" { d.tab = .securite }
            if name == "admin-fonctions" { d.tab = .fonctions }
        case "membre":
            var s = space(teams: [EspaceStatus.Team(id: team, name: "Acme", role: "membre", cree: 1_795_460_966_324)])
            s.email = "victor@acme.fr"
            d.data.spaces = [s]
            d.data.status[key] = status(admin: false)
            d.data.cards = cards(); d.data.cardsEnabled = true
            d.data.loaded = true
        default: // plusieurs : deux équipes du même nom, dont une ancienne illisible
            let old = EspaceStatus.Team(id: "e_demo_old", name: "Acme", role: "admin", cree: 1_795_200_000_000)
            d.data.spaces = [space(teams: [old, acme])]
            d.data.status[key] = status(admin: true)
            d.data.statusError[TeamRef(server: server, team: "e_demo_old").key] = "registre : entrée 1 : corps illisible"
            d.data.cards = cards(); d.data.cardsEnabled = true
            d.data.loaded = true
        }
        return d
    }
}
