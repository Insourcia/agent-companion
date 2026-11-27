import AgtCore
import SwiftUI

/// État d'un espace rendu par `espace.status`.
struct EspaceStatus: Decodable, Identifiable {
    var server: String
    var email: String
    var accountID: String
    var deviceName: String
    var natsURL: String
    var teams: [Team]
    var canCreateTeam: Bool
    var refreshedAt: Int64?
    var jeton_present: Bool?
    var cles: String?
    var empreinte: String?
    var id: String { server }

    struct Team: Decodable, Identifiable {
        var id: String
        var name: String
        var role: String
    }
}

/// Réglages › Espace : connexion de ce Mac à un ou plusieurs espaces d'équipe auto-hébergés, et pour chaque équipe
/// son registre chiffré (appareils, invitations, clé de secours).
///
/// Parcours : adresse du serveur et e-mail, puis le code reçu par e-mail. Le Mac crée ses clés (Secure Enclave),
/// s'enregistre comme appareil et reçoit un jeton rangé dans le trousseau.
struct EspaceSettingsView: View {
    @EnvironmentObject var model: AppModel
    /// Capture de recette : toutes les équipes dépliées.
    var expandAll = false
    @State private var spaces: [EspaceStatus] = []
    @State private var server = ""
    @State private var email = ""
    @State private var code = ""
    @State private var codeSentTo: String?
    @State private var busy = false
    @State private var message: String?
    @State private var checks: [String: String] = [:]
    @State private var newTeam: [String: String] = [:]
    @State private var newTeamRecovery = false
    @State private var expanded: Set<String> = []
    @State private var status: [String: TeamStatus] = [:]
    @State private var statusError: [String: String] = [:]
    @State private var invitations: [String: [PendingInvitation]] = [:]
    @State private var received: [String: [ReceivedInvitation]] = [:]
    /// Secrets montrés une seule fois : code d'invitation, clé de secours.
    @State private var shown: [String: String] = [:]
    @State private var inviteEmail: [String: String] = [:]
    @State private var joinCode: [String: String] = [:]
    @State private var removal: Removal?
    /// Espace dont la déconnexion attend confirmation.
    @State private var leaving: String?

    struct Removal: Identifiable {
        var server: String
        var team: String
        var account: String
        var label: String
        var id: String { server + team + account }
    }

    static func key(_ server: String, _ team: String) -> String { server + " " + team }

    var body: some View {
        Form {
            Section {
                Text("L'espace synchronise ce qui sert à collaborer : même sujet, salles partagées, kit d'équipe, sessions envoyées à un collègue. Tout y arrive chiffré par ce Mac ; le serveur ne voit que qui écrit, quand et combien.")
                    .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(spaces) { s in spaceSection(s) }
            Section(spaces.isEmpty ? "Se connecter à un espace" : "Se connecter à un autre espace") {
                TextField("Adresse du serveur", text: $server, prompt: Text("https://espace.exemple.ts.net"))
                    .disabled(codeSentTo != nil)
                TextField("E-mail", text: $email, prompt: Text("prenom@exemple.fr"))
                    .disabled(codeSentTo != nil)
                if let sentTo = codeSentTo {
                    TextField("Code reçu", text: $code, prompt: Text("6 chiffres"))
                    Text(L(format: "Un code a été envoyé à %@ s'il est admis sur ce serveur. Il expire dans 10 minutes ; le serveur en envoie un par minute au plus.", sentTo))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                    HStack {
                        Button("Se connecter") { connect() }.disabled(busy || code.trimmingCharacters(in: .whitespaces).count < 6)
                        Button("Recommencer") { codeSentTo = nil; code = "" }.disabled(busy)
                    }
                } else {
                    Button("Recevoir un code") { askCode() }.disabled(busy || server.isEmpty || !email.contains("@"))
                }
            }
            if let message {
                Section { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
        .onAppear { load() }
        .onChange(of: model.lastDataAt) { _, _ in load() }
        .confirmationDialog(removal.map { L(format: "Retirer %@ de l'équipe ?", $0.label) } ?? "", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { r in
            Button("Retirer", role: .destructive) { removeMember(r) }
        } message: { _ in
            Text("Ses connexions sont coupées tout de suite et une nouvelle clé est tirée pour les autres : il ne lira plus rien de nouveau. Ce qu'il a déjà lu reste chez lui.")
        }
        .confirmationDialog(leaving.map { L(format: "Déconnecter ce Mac de %@ ?", $0) } ?? "", isPresented: Binding(
            get: { leaving != nil }, set: { if !$0 { leaving = nil } }), presenting: leaving) { s in
            Button("Se déconnecter", role: .destructive) { disconnect(s) }
        } message: { _ in
            Text("Ce Mac est retiré de l'espace et ses clés effacées ; ce que le kit des équipes a posé dans les profils est retiré. Pour revenir, il faudra se reconnecter, puis être réadmis dans chaque équipe avec un code (créé depuis un autre de vos Mac, ou par la personne qui vous invite).")
        }
    }

    func spaceSection(_ s: EspaceStatus) -> some View {
        Section(s.server) {
            LabeledContent("Compte", value: s.email)
            LabeledContent("Ce Mac", value: L(format: "%@ · clés : %@", s.deviceName, Self.keysLabel(s.cles)))
            if let fp = s.empreinte {
                LabeledContent("Empreinte de ce Mac") { Text(fp).font(Typo.mono).textSelection(.enabled) }
            }
            if s.jeton_present == false {
                Text("Jeton absent du trousseau : se déconnecter puis se reconnecter.").font(Typo.secondary).foregroundStyle(.red)
            }
            ForEach(received[s.server] ?? [], id: \.id) { inv in receivedRow(s, inv) }
            if s.teams.isEmpty {
                Text("Aucune équipe pour l'instant.").font(Typo.secondary).foregroundStyle(.secondary)
            }
            ForEach(s.teams) { t in
                DisclosureGroup(isExpanded: Binding(
                    get: { expanded.contains(Self.key(s.server, t.id)) },
                    set: { open in
                        if open { expanded.insert(Self.key(s.server, t.id)); loadTeam(s.server, t.id) }
                        else { expanded.remove(Self.key(s.server, t.id)) }
                    })) {
                    teamDetail(s, t)
                } label: {
                    HStack {
                        Text(t.name)
                        Text(t.role == "admin" ? L("admin") : L("membre")).font(Typo.secondary).foregroundStyle(.secondary)
                        Spacer()
                        if let c = checks[s.server + t.id] {
                            Text(c).font(Typo.secondary).foregroundStyle(c == L("connexion NATS : ok") ? Color.secondary : Color.red).lineLimit(2)
                        }
                        Button("Vérifier") { verify(s.server, t.id) }.disabled(busy)
                    }
                }
            }
            if s.canCreateTeam {
                HStack {
                    TextField("Nouvelle équipe", text: Binding(get: { newTeam[s.server] ?? "" }, set: { newTeam[s.server] = $0 }), prompt: Text("Nom de l'équipe"))
                    Toggle("Clé de secours", isOn: $newTeamRecovery).toggleStyle(.checkbox)
                    Button("Créer") { createTeam(s.server) }.disabled(busy || (newTeam[s.server] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if let rec = shown["secours " + s.server] { secretBox(L("Clé de secours de la nouvelle équipe, à noter hors de ce Mac. Elle ne sera plus affichée."), rec) }
            HStack {
                Button("Actualiser") { refresh(s.server) }.disabled(busy)
                Button("Se déconnecter", role: .destructive) { leaving = s.server }.disabled(busy)
            }
        }
    }

    // MARK: Équipe

    @ViewBuilder
    func teamDetail(_ s: EspaceStatus, _ t: EspaceStatus.Team) -> some View {
        let k = Self.key(s.server, t.id)
        if let st = status[k] {
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Empreinte de l'équipe") { Text(st.empreinte_equipe).font(Typo.mono).textSelection(.enabled) }
                Text(L(format: "Clé de l'époque %lld · %@", Int64(st.epoque), st.secours ? L("clé de secours en place") : L("sans clé de secours")))
                    .font(Typo.secondary).foregroundStyle(.secondary)
                if !st.retires.isEmpty {
                    Text(L(format: "Appareils partis du serveur retirés du registre : %lld. Nouvelle clé tirée.", Int64(st.retires.count)))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
                if !st.cles_refusees.isEmpty {
                    Text(L(format: "Clé refusée pour %@ : celle que le serveur remet à ce Mac n'est pas celle que le registre a engagée. Ce qui a été écrit à ces époques reste illisible ici ; prévenir un admin de l'équipe.",
                           Self.epochsLabel(st.cles_refusees)))
                        .font(Typo.secondary).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                ForEach(st.appareils, id: \.id) { dev in deviceRow(s, t, st, dev) }
                ForEach(st.a_confirmer, id: \.id) { dev in ownDeviceRow(s, t, dev) }
                invitationsPart(s, t, st)
                if st.admin { adminPart(s, t, st) }
                KitSection(server: s.server, team: t.id)
            }
            .padding(.vertical, 4)
        } else if let err = statusError[k] {
            VStack(alignment: .leading, spacing: 6) {
                Text(err).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled)
                if err.contains("pas encore inscrit") || err.contains("n'a pas de code") {
                    Text("Sur un Mac déjà inscrit dans cette équipe : Réglages › Espace, déplier l'équipe, « Créer un code » en face de ce Mac. Taper ensuite ce code ici, dans l'invitation qui apparaît plus haut, puis approuver depuis l'autre Mac.")
                        .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if err.contains("registre vide"), t.role == "admin" {
                    Button("Créer les clés de l'équipe") {
                        run("espace.equipe.cles", ["serveur": .string(s.server), "equipe": .string(t.id)]) { _ in loadTeam(s.server, t.id) }
                    }.disabled(busy)
                }
            }
        } else {
            Text("Lecture du registre…").font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    func deviceRow(_ s: EspaceStatus, _ t: EspaceStatus.Team, _ st: TeamStatus, _ dev: TeamStatus.Device) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(dev.moi ? L(format: "%@ (ce Mac)", dev.nom ?? dev.id) : (dev.nom ?? dev.id))
                Text("\(dev.email ?? dev.compte) · \(dev.empreinte)").font(Typo.mono).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if dev.admin { Text("admin").font(Typo.secondary).foregroundStyle(.secondary) }
            if st.admin, dev.compte != s.accountID {
                Button("Retirer") { removal = Removal(server: s.server, team: t.id, account: dev.compte, label: dev.email ?? dev.compte) }
                    .disabled(busy)
            }
        }
    }

    /// Autre Mac de mon compte, connu du serveur et absent du registre. Il n'y entre qu'avec un code créé ici et tapé
    /// là-bas : c'est ce code qui prouve que les clés présentées par le serveur sont bien les siennes.
    func ownDeviceRow(_ s: EspaceStatus, _ t: EspaceStatus.Team, _ dev: TeamStatus.Device) -> some View {
        let k = Self.key(s.server, t.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(L(format: "Autre Mac de votre compte à inscrire : %@", dev.nom ?? dev.id))
                Spacer()
                Button("Créer un code") {
                    run("espace.appareil.ajouter", ["serveur": .string(s.server), "equipe": .string(t.id)]) { r in
                        shown["mac " + k] = r["code"]?.stringValue
                        loadTeam(s.server, t.id)
                    }
                }.disabled(busy)
            }
            Text("Le code se tape sur ce Mac-là, dans Réglages › Espace ; l'inscription s'approuve ensuite ici. Sans ce code, le serveur pourrait glisser un appareil à lui.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let c = shown["mac " + k] {
                secretBox(L("Code à taper sur l'autre Mac. Il ne sera plus affiché ; ce Mac le garde pour vérifier la réponse."), c)
            }
        }
    }

    /// Invitations ouvertes : toutes pour un admin, celles de ses propres Mac pour un membre. Seul le Mac qui a créé
    /// le code peut approuver.
    @ViewBuilder
    func invitationsPart(_ s: EspaceStatus, _ t: EspaceStatus.Team, _ st: TeamStatus) -> some View {
        let k = Self.key(s.server, t.id)
        let list = (invitations[k] ?? []).filter { st.admin || $0.mienne }
        if st.admin || !list.isEmpty {
            Divider()
            Text("Invitations").font(Typo.secondary).fontWeight(.semibold)
        }
        ForEach(list, id: \.id) { inv in
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(inv.mienne ? L("Un autre de mes Mac") : inv.email)
                    Text(Self.invitationLabel(inv)).font(Typo.secondary).foregroundStyle(inv.statut == .preuve_fausse ? Color.red : Color.secondary)
                }
                Spacer()
                if inv.statut == .preuve_ok {
                    Button("Approuver") {
                        run("espace.approuver", ["serveur": .string(s.server), "equipe": .string(t.id), "invitation": .string(inv.id)]) { _ in
                            if inv.mienne { shown["mac " + k] = nil }
                            loadTeam(s.server, t.id)
                        }
                    }.disabled(busy)
                }
                Button("Annuler") {
                    run("espace.invitation.annuler", ["serveur": .string(s.server), "equipe": .string(t.id), "invitation": .string(inv.id)]) { _ in
                        loadTeam(s.server, t.id)
                    }
                }.disabled(busy)
            }
        }
    }

    @ViewBuilder
    func adminPart(_ s: EspaceStatus, _ t: EspaceStatus.Team, _ st: TeamStatus) -> some View {
        let k = Self.key(s.server, t.id)
        HStack {
            TextField("E-mail à inviter", text: Binding(get: { inviteEmail[k] ?? "" }, set: { inviteEmail[k] = $0 }), prompt: Text("prenom@exemple.fr"))
            Button("Inviter") {
                run("espace.inviter", ["serveur": .string(s.server), "equipe": .string(t.id), "email": .string(inviteEmail[k] ?? "")]) { r in
                    shown["code " + k] = r["code"]?.stringValue
                    inviteEmail[k] = ""
                    loadTeam(s.server, t.id)
                }
            }.disabled(busy || !(inviteEmail[k] ?? "").contains("@"))
        }
        if let c = shown["code " + k] {
            secretBox(L("Code d'invitation à transmettre de vive voix ou par message direct, jamais par le même e-mail. Il ne sera plus affiché ; ce Mac le garde pour vérifier la réponse."), c)
        }
        if !st.secours {
            Button("Créer une clé de secours") {
                run("espace.secours", ["serveur": .string(s.server), "equipe": .string(t.id)]) { r in
                    shown["secours " + k] = r["cle_secours"]?.stringValue
                    loadTeam(s.server, t.id)
                }
            }.disabled(busy)
        }
        if let rec = shown["secours " + k] {
            secretBox(L("Clé de secours, à noter hors de ce Mac. Elle relit le kit de l'équipe si tous les Mac sont perdus. Elle ne sera plus affichée."), rec)
        }
    }

    static func epochsLabel(_ epochs: [Int]) -> String {
        epochs.count == 1 ? L(format: "l'époque %lld", Int64(epochs[0]))
            : L(format: "les époques %@", epochs.map(String.init).joined(separator: ", "))
    }

    static func invitationLabel(_ inv: PendingInvitation) -> String {
        switch inv.statut {
        case .attente: L("En attente de la réponse de l'invité")
        case .preuve_ok: L(format: "A répondu avec le bon code depuis %@ · %@", inv.appareil ?? "?", inv.empreinte ?? "")
        case .preuve_fausse: L("A répondu avec un code faux : lui renvoyer le code, ou annuler l'invitation")
        case .secret_absent: L("A répondu, mais le code n'est pas sur ce Mac : approuver depuis le Mac qui a invité")
        }
    }

    func secretBox(_ caption: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(caption).font(Typo.secondary).foregroundStyle(.secondary)
            Text(value).font(Typo.mono).textSelection(.enabled)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.yellow.opacity(0.12)))
    }

    func receivedRow(_ s: EspaceStatus, _ inv: ReceivedInvitation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(format: "Invitation dans l'équipe « %@ »", inv.nom))
            Text(inv.repondu
                 ? L("Réponse envoyée : elle s'approuve sur le Mac qui a créé le code. Puis Actualiser.")
                 : L("Saisissez le code transmis directement par la personne qui vous invite, ou affiché sur votre autre Mac."))
                .font(Typo.secondary).foregroundStyle(.secondary)
            HStack {
                TextField("Code d'invitation", text: Binding(get: { joinCode[inv.id] ?? "" }, set: { joinCode[inv.id] = $0 }),
                          prompt: Text("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XX"))
                    .font(Typo.mono)
                Button(inv.repondu ? L("Répondre à nouveau") : L("Rejoindre")) {
                    run("espace.rejoindre", ["serveur": .string(s.server), "invitation": .string(inv.id), "code": .string(joinCode[inv.id] ?? "")]) { _ in
                        joinCode[inv.id] = ""
                    }
                }.disabled(busy || (joinCode[inv.id] ?? "").filter { $0.isLetter || $0.isNumber }.count < 26)
            }
        }
    }

    // MARK: Actions

    static func keysLabel(_ k: String?) -> String {
        switch k {
        case "enclave": return L("Secure Enclave")
        case "logiciel": return L("trousseau")
        default: return L("absentes")
        }
    }

    func load() {
        Task {
            guard let raw = try? await model.client.call("espace.status") else { return }
            spaces = (try? raw["espaces"]?.decode([EspaceStatus].self)) ?? []
            AppUpdater.shared.use(servers: spaces.map(\.server))
            if expandAll { for s in spaces { for t in s.teams { expanded.insert(Self.key(s.server, t.id)) } } }
            for s in spaces {
                if let r = try? await model.client.call("espace.invitations", ["serveur": .string(s.server)]) {
                    received[s.server] = (try? r["invitations"]?.decode([ReceivedInvitation].self)) ?? []
                }
            }
            for k in expanded {
                let parts = k.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                loadTeam(parts[0], parts[1])
            }
        }
    }

    func loadTeam(_ server: String, _ team: String) {
        let k = Self.key(server, team)
        Task {
            do {
                let r = try await model.client.call("espace.equipe.etat", ["serveur": .string(server), "equipe": .string(team)])
                status[k] = try r.decode(TeamStatus.self)
                statusError[k] = nil
            } catch {
                status[k] = nil
                statusError[k] = "\(error)"
            }
            // Un membre n'y voit que les invitations de ses propres Mac ; un Mac pas encore inscrit, rien.
            if let r = try? await model.client.call("espace.equipe.invitations", ["serveur": .string(server), "equipe": .string(team)]) {
                invitations[k] = (try? r["invitations"]?.decode([PendingInvitation].self)) ?? []
            } else {
                invitations[k] = []
            }
        }
    }

    func run(_ method: String, _ params: [String: JSONValue], then: @escaping (JSONValue) -> Void = { _ in }) {
        busy = true
        message = nil
        Task {
            let r = await model.act(method, params) { message = $0 }
            busy = false
            if let r { then(r) }
            load()
        }
    }

    func askCode() {
        run("espace.code", ["serveur": .string(server), "email": .string(email)]) { r in
            if let s = r["serveur"]?.stringValue { server = s }
            codeSentTo = email
        }
    }

    func connect() {
        run("espace.connecter", ["serveur": .string(server), "email": .string(email), "code": .string(code)]) { _ in
            codeSentTo = nil; code = ""; server = ""; email = ""
        }
    }

    func refresh(_ s: String) { run("espace.rafraichir", ["serveur": .string(s)]) }

    func disconnect(_ s: String) {
        run("espace.deconnecter", ["serveur": .string(s)]) { r in
            var problems: [String] = []
            if let e = r["erreur_serveur"]?.stringValue { problems.append(L(format: "le serveur n'a pas pu retirer l'appareil : %@", e)) }
            problems += r["erreurs_kit"]?.stringArray ?? []
            if !problems.isEmpty { message = L(format: "Déconnecté de ce Mac, mais : %@", problems.joined(separator: " ; ")) }
        }
    }

    func createTeam(_ s: String) {
        let name = newTeam[s] ?? ""
        run("espace.equipe.creer", ["serveur": .string(s), "nom": .string(name), "secours": .bool(newTeamRecovery)]) { r in
            newTeam[s] = ""
            if let rec = r["cle_secours"]?.stringValue { shown["secours " + s] = rec }
            if let e = r["erreur_cles"]?.stringValue { message = L(format: "Équipe créée, mais ses clés n'ont pas pu être écrites : %@", e) }
        }
    }

    func removeMember(_ r: Removal) {
        run("espace.membre.retirer", ["serveur": .string(r.server), "equipe": .string(r.team), "compte": .string(r.account)]) { _ in
            loadTeam(r.server, r.team)
        }
    }

    func verify(_ s: String, _ team: String) {
        run("espace.verifier", ["serveur": .string(s), "equipe": .string(team)]) { r in
            checks[s + team] = r["ok"]?.boolValue == true ? L("connexion NATS : ok") : (r["erreur"]?.stringValue ?? L("échec"))
        }
    }
}
