import AgtCore
import AppKit
import SwiftUI

/// Envoi d'une session à un collègue et réception (ticket « App : envoyer et reprendre une session ») : relecture de
/// ce qui part (secrets masqués, état git), puis chez le collègue, reprise dans son profil et son clone.
struct SendTarget: Identifiable { let id: String }

/// Envoi annoncé par un message du bus (`envoi:<id>`).
struct EnvoiRef: Identifiable, Hashable {
    var bus: String
    var id: String
    var session: Bool

    /// Envoi annoncé par ce message, sur une équipe de l'espace.
    static func from(bus: String, text: String) -> EnvoiRef? {
        guard bus.hasPrefix("espace-"), let id = EnvoiPointer.parse(text) else { return nil }
        return EnvoiRef(bus: bus, id: id, session: text.hasPrefix("session «"))
    }
}

struct EnvoiFinding: Decodable, Hashable { var sorte: String; var extrait: String }

struct SendPrep: Decodable {
    struct GitInfo: Decodable {
        var racine: String; var remote: String?; var branche: String?; var amont: String?; var contenu_dans: String?
        var en_avance: Int; var pousse: Bool; var modifies: [String]; var nb_modifies: Int
    }
    struct Team: Decodable, Hashable { var bus: String; var nom: String; var membres: [String] }
    var preparation: String
    var titre: String
    var en_cours: Bool
    var taille: Int64
    var fichiers: Int
    var git: GitInfo?
    var masques: [EnvoiFinding]
    var nb_masques: Int
    var douteux: [EnvoiFinding]
    var nb_douteux: Int
    var equipes: [Team]
}

struct SendSessionSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    let sessionID: String
    @State private var prep: SendPrep?
    @State private var error: String?
    @State private var busy = false
    @State private var maskDoubtful = false
    @State private var bus = ""
    @State private var to = ""
    @State private var note = ""
    @State private var sent: String?
    @State private var reviewHeight: CGFloat = 0

    var team: SendPrep.Team? { prep?.equipes.first { $0.bus == bus } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(prep.map { L(format: "Envoyer « %@ » à un collègue", $0.titre) } ?? L("Envoyer la session à un collègue")).font(.title3.weight(.semibold))
            Text("Le transcript part chiffré pour les Mac du collègue, avec la branche et le dernier commit. Aucun fichier du dépôt : le code passe par git. Le collègue la reprend sous son propre compte Claude.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if let sent {
                Label(sent, systemImage: "checkmark.circle").foregroundStyle(theme.text)
            } else if let p = prep {
                // Hauteur du contenu, plafonnée : une relecture courte ne laisse pas de vide sous elle.
                ScrollView {
                    review(p).frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { reviewHeight = $0 }
                }
                .frame(height: min(max(reviewHeight, 40), 380))
                Divider()
                destination(p)
            } else if error == nil {
                HStack { ProgressView().controlSize(.small); Text("Relecture du transcript…").foregroundStyle(.secondary) }
            }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if sent != nil {
                    Button("Fermer") { dismiss() }.themedButton(primary: true).keyboardShortcut(.defaultAction)
                } else {
                    Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Envoyer") { send() }.themedButton(primary: true).keyboardShortcut(.defaultAction)
                        .disabled(busy || prep == nil || to.isEmpty)
                }
            }
        }
        .padding(24)
        .frame(width: 600)
        .background(theme.bg)
        .task { await prepare() }
    }

    @ViewBuilder
    func review(_ p: SendPrep) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L(format: "%lld fichier(s), %@", Int64(p.fichiers), ByteCountFormatter.string(fromByteCount: p.taille, countStyle: .file)))
                .font(Typo.secondary).foregroundStyle(.secondary)
            if p.en_cours {
                Text("Session en cours : l'envoi part tel que le transcript est maintenant.").font(Typo.secondary).foregroundStyle(.orange)
            }
            gitPart(p.git)
            if p.nb_masques == 0 && p.nb_douteux == 0 && !maskDoubtful {
                Text("Aucun secret ni chaîne douteuse repéré dans le transcript.").font(Typo.secondary).foregroundStyle(.secondary)
            }
            if p.nb_masques > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L(format: "%lld secret(s) masqué(s)", Int64(p.nb_masques))).font(Typo.body.weight(.semibold))
                    if !p.masques.isEmpty { findings(p.masques, label: L("Voir ce qui est masqué")) }
                }
            }
            if p.nb_douteux > 0 || maskDoubtful {
                VStack(alignment: .leading, spacing: 4) {
                    Text(maskDoubtful ? L(format: "%lld chaîne(s) douteuse(s), masquée(s) aussi", Int64(p.nb_douteux))
                                      : L(format: "%lld chaîne(s) douteuse(s), laissée(s) telle(s) quelle(s)", Int64(p.nb_douteux)))
                        .font(Typo.body.weight(.semibold))
                    Toggle("Masquer aussi les chaînes douteuses", isOn: $maskDoubtful).toggleStyle(.checkbox)
                        .onChange(of: maskDoubtful) { _, _ in Task { await prepare() } }
                        .disabled(busy)
                    if !p.douteux.isEmpty { findings(p.douteux, label: L("Voir les chaînes douteuses")) }
                }
            }
        }
    }

    @ViewBuilder
    func gitPart(_ g: SendPrep.GitInfo?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let g {
                Text(L(format: "Dépôt %@, branche %@", g.remote ?? L("sans remote"), g.branche ?? L("détachée"))).textSelection(.enabled)
                if g.pousse, let c = g.contenu_dans, c != g.amont {
                    Text(L(format: "Dernier commit déjà sur la branche distante %@ : le collègue récupère celle-ci.", c))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
                if !g.pousse {
                    HStack {
                        Text(g.amont == nil ? L("Branche jamais poussée : le collègue ne pourra pas la récupérer.")
                                            : L(format: "%lld commit(s) pas encore poussé(s).", Int64(g.en_avance)))
                            .font(Typo.secondary).foregroundStyle(.orange)
                        Spacer()
                        if g.remote != nil, g.branche != nil { Button("Pousser la branche") { push() }.disabled(busy) }
                    }
                }
                if g.nb_modifies > 0 {
                    Text(L(format: "%lld fichier(s) modifié(s) non commité(s) : ils ne partent pas.", Int64(g.nb_modifies)))
                        .font(Typo.secondary).foregroundStyle(.orange)
                    DisclosureGroup("Voir les fichiers") {
                        Text(g.modifies.joined(separator: "\n")).font(Typo.monoSmall).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(Typo.secondary)
                }
            } else {
                Text("Dossier hors d'un dépôt git : le collègue choisira où reprendre la session.").font(Typo.secondary).foregroundStyle(.secondary)
            }
        }
    }

    func findings(_ f: [EnvoiFinding], label: String) -> some View {
        DisclosureGroup(label) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(f, id: \.self) { x in
                    Text(verbatim: "\(x.sorte) : \(x.extrait)").font(Typo.monoSmall).foregroundStyle(.secondary).textSelection(.enabled)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.font(Typo.secondary)
    }

    @ViewBuilder
    func destination(_ p: SendPrep) -> some View {
        if p.equipes.isEmpty {
            Text("Aucune équipe de l'espace joignable : se connecter dans Réglages › Espace.").font(Typo.secondary).foregroundStyle(.orange)
        } else {
            Form {
                if p.equipes.count > 1 {
                    Picker("Équipe", selection: $bus) { ForEach(p.equipes, id: \.bus) { Text($0.nom).tag($0.bus) } }
                        .onChange(of: bus) { _, _ in to = "" }
                }
                Picker("Destinataire", selection: $to) {
                    Text("Choisir…").tag("")
                    ForEach(team?.membres ?? [], id: \.self) { Text($0).tag($0) }
                }
                TextField("Mot pour le collègue", text: $note, prompt: Text("facultatif"))
            }
            .formStyle(.columns)
        }
    }

    func prepare() async {
        busy = true; defer { busy = false }
        error = nil
        do {
            let r = try await model.client.call("envoi.preparer", ["session": .string(sessionID), "masquer_douteux": .bool(maskDoubtful)])
            let p = try r.decode(SendPrep.self)
            prep = p
            if !p.equipes.contains(where: { $0.bus == bus }) { bus = p.equipes.first?.bus ?? ""; to = "" }
        } catch {
            self.error = Self.message(error)
        }
    }

    func push() {
        Task {
            busy = true
            let r = await model.act("envoi.pousser", ["session": .string(sessionID)]) { self.error = $0 }
            busy = false
            if r != nil { await prepare() }
        }
    }

    func send() {
        guard let p = prep else { return }
        Task {
            busy = true; defer { busy = false }
            var params: [String: JSONValue] = ["preparation": .string(p.preparation), "bus": .string(bus), "a": .string(to)]
            if !note.trimmingCharacters(in: .whitespaces).isEmpty { params["note"] = .string(note) }
            if await model.act("envoi.envoyer", params, onRefused: { self.error = $0 }) != nil {
                sent = L(format: "Envoyée à %@. Le collègue la retrouve dans le fil du bus de l'équipe.", to)
            }
        }
    }

    static func message(_ e: Error) -> String {
        if case AgtClient.Failure.remote(let r) = e { return r.message }
        return "\(e)"
    }
}

struct EnvoiInfo: Decodable {
    struct Session: Decodable {
        struct GitRef: Decodable { var remote: String; var commit: String; var pousse: Bool; var sous_dossier: String; var branche: String?; var depuis_home: String? }
        var id: String; var titre: String?; var dossier_origine: String; var masques: Int; var taille: Int64; var fichiers: Int
        var git: GitRef?; var deja_la: [String]
    }
    struct Profile: Decodable, Hashable { var dossier: String; var nom: String }
    var id: String
    var type: String
    var nom: String
    var de: String
    var note: String?
    var taille: Int64?
    var session: Session?
    var dossiers: [String]?
    var suggestion: String?
    var profils: [Profile]?
}

struct EnvoiReceived: Decodable { var type: String; var commande: String?; var chemin: String?; var session: String? }

struct ReceiveSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    let ref: EnvoiRef
    @State private var info: EnvoiInfo?
    @State private var received: EnvoiReceived?
    @State private var error: String?
    @State private var busy = false
    @State private var profile = ""
    /// `clone:<chemin>`, `cloner` ou `autre`.
    @State private var choice = ""
    @State private var cloneTo = ""
    @State private var other = ""
    @State private var notes: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text((info.map { $0.type == "session" } ?? ref.session) ? L("Reprendre une session reçue") : L("Fichier reçu")).font(.title3.weight(.semibold))
            Divider()
            if let r = received {
                done(r)
            } else if let i = info {
                if let s = i.session { sessionPart(i, s) } else { filePart(i) }
            } else if error == nil {
                HStack { ProgressView().controlSize(.small); Text("Ouverture de l'envoi…").foregroundStyle(.secondary) }
            }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if received != nil || info == nil {
                    Button("Fermer") { dismiss() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                    if info?.session != nil {
                        Button("Reprendre") { resume() }.themedButton(primary: true).keyboardShortcut(.defaultAction).disabled(busy || !canResume)
                    } else {
                        Button("Enregistrer sous…") { saveAs() }.disabled(busy)
                        Button("Enregistrer dans Téléchargements") { save(nil) }.themedButton(primary: true).keyboardShortcut(.defaultAction).disabled(busy)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 560)
        .background(theme.bg)
        .task { await load() }
    }

    var folder: String { choice.hasPrefix("clone:") ? String(choice.dropFirst(6)) : choice == "cloner" ? cloneTo : other }
    var canResume: Bool { !profile.isEmpty && !folder.isEmpty }

    @ViewBuilder
    func sessionPart(_ i: EnvoiInfo, _ s: EnvoiInfo.Session) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(format: "« %@ », envoyée par %@", s.titre ?? i.nom, i.de)).font(Typo.body.weight(.semibold))
            if let n = i.note { Text(n).textSelection(.enabled) }
            if let g = s.git {
                Text(L(format: "Dépôt %@, %@", g.remote, g.branche.map { L(format: "branche %@", $0) } ?? L("branche non poussée par l'expéditeur")))
                    .font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text(L(format: "%lld fichier(s), %@ · %lld secret(s) masqué(s) par l'expéditeur", Int64(s.fichiers),
                   ByteCountFormatter.string(fromByteCount: s.taille, countStyle: .file), Int64(s.masques)))
                .font(Typo.secondary).foregroundStyle(.secondary)
            if !s.deja_la.isEmpty {
                Text(L(format: "Déjà sur ce Mac (%@) : la copie du profil choisi sera complétée.", s.deja_la.joined(separator: ", ")))
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
        }
        Form {
            Picker("Profil", selection: $profile) {
                Text("Choisir…").tag("")
                ForEach(i.profils ?? [], id: \.self) { Text($0.nom).tag($0.dossier) }
            }
            Picker("Dossier", selection: $choice) {
                ForEach(i.dossiers ?? [], id: \.self) { Text(Self.short($0)).tag("clone:\($0)") }
                if s.git != nil { Text("Cloner le dépôt…").tag("cloner") }
                Text("Autre dossier…").tag("autre")
            }
            .pickerStyle(.radioGroup)
            if choice == "cloner" {
                HStack {
                    TextField("Cloner dans", text: $cloneTo).font(Typo.mono)
                    Button("Choisir…") { if let u = pick(L("Cloner ici")) { cloneTo = u.appendingPathComponent((cloneTo as NSString).lastPathComponent).path } }
                }
            } else if choice == "autre" {
                HStack {
                    Text(other.isEmpty ? L("aucun dossier choisi") : Self.short(other)).font(Typo.mono).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choisir…") { if let u = pick(L("Reprendre ici")) { other = u.path } }
                }
            }
        }
        .formStyle(.columns)
        if s.git != nil, choice == "autre" {
            Text("Le dossier doit être un clone du même dépôt.").font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    func filePart(_ i: EnvoiInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(format: "« %@ », envoyé par %@", i.nom, i.de)).font(Typo.body.weight(.semibold))
            if let t = i.taille { Text(ByteCountFormatter.string(fromByteCount: t, countStyle: .file)).font(Typo.secondary).foregroundStyle(.secondary) }
            if let n = i.note { Text(n).textSelection(.enabled) }
        }
    }

    @ViewBuilder
    func done(_ r: EnvoiReceived) -> some View {
        if let c = r.commande {
            Text("Session reprise sur ce Mac.").font(Typo.body.weight(.semibold))
            ForEach(notes, id: \.self) { Text("git : " + $0).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled) }
            Text(c).font(Typo.monoSmall).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Copier la commande") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c, forType: .string) }
                if let sid = r.session { Button("Ouvrir dans le terminal") { Task { await model.act("sessions.open", ["id": .string(sid)], onRefused: { self.error = $0 }) } } }
            }
        } else if let path = r.chemin {
            Text("Fichier enregistré.").font(Typo.body.weight(.semibold))
            Text(Self.short(path)).font(Typo.mono).textSelection(.enabled)
            Button("Afficher dans le Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
    }

    static func short(_ p: String) -> String {
        let home = NSHomeDirectory()
        return p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
    }

    func pick(_ prompt: String) -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.allowsMultipleSelection = false
        p.prompt = prompt
        return p.runModal() == .OK ? p.url : nil
    }

    func load() async {
        do {
            let all = try await model.client.call("envoi.recus", .object([:]))
            if let r = all[ref.id], let rec = try? r.decode(EnvoiReceived.self) { received = rec; return }
            let r = try await model.client.call("envoi.ouvrir", ["bus": .string(ref.bus), "id": .string(ref.id)])
            let i = try r.decode(EnvoiInfo.self)
            info = i
            if let ps = i.profils, ps.count == 1 { profile = ps[0].dossier }
            cloneTo = i.suggestion ?? ""
            if let first = i.dossiers?.first { choice = "clone:\(first)" } else { choice = i.session?.git != nil ? "cloner" : "autre" }
        } catch {
            self.error = SendSessionSheet.message(error)
        }
    }

    func resume() {
        Task {
            busy = true; defer { busy = false }
            error = nil
            let p: [String: JSONValue] = ["bus": .string(ref.bus), "id": .string(ref.id), "profil": .string(profile), "dossier": .string(folder),
                                          "cloner": .bool(choice == "cloner"), "ouvrir": true]
            guard let r = await model.act("envoi.reprendre", p, onRefused: { self.error = $0 }) else { return }
            notes = r["git"]?.stringArray ?? []
            if let e = r["erreur_ouverture"]?.stringValue { error = L(format: "Session importée, mais le terminal ne s'est pas ouvert : %@", e) }
            received = EnvoiReceived(type: "session", commande: r["commande"]?.stringValue, chemin: nil, session: r["session"]?.stringValue)
        }
    }

    func saveAs() {
        let p = NSSavePanel()
        p.nameFieldStringValue = info?.nom ?? ""
        p.canCreateDirectories = true
        guard p.runModal() == .OK, let u = p.url else { return }
        // Le panneau a déjà demandé s'il fallait remplacer : on libère la place.
        if FileManager.default.fileExists(atPath: u.path) { try? FileManager.default.trashItem(at: u, resultingItemURL: nil) }
        save(u.path)
    }

    func save(_ destination: String?) {
        Task {
            busy = true; defer { busy = false }
            error = nil
            var p: [String: JSONValue] = ["bus": .string(ref.bus), "id": .string(ref.id)]
            if let destination { p["destination"] = .string(destination) }
            guard let r = await model.act("envoi.recevoir", p, onRefused: { self.error = $0 }) else { return }
            received = EnvoiReceived(type: "fichier", commande: nil, chemin: r["chemin"]?.stringValue, session: nil)
        }
    }
}
