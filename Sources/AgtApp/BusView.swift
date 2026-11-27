import AgtCore
import GRDB
import SwiftUI

/// Fils du bus (spec §8, document UX §4.6, P10) : sélecteur de bus, état de la connexion, liste des fils,
/// messages avec leur séquence NATS, Aller à la session, Marquer lu, réponse avec portée.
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

    /// Étiquette de la session de ce poste qui a ouvert le fil, tant que le correspondant n'y a pas répondu.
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
    /// Nom montré : l'équipe pour un bus de l'espace, le dossier sinon.
    var label: String
    /// Équipe de l'espace : chiffré, sans les scripts de `~/.agent-bus`.
    var espace: Bool
}

extension AppModel {
    /// Sort un message envoyé de son fil (`bus.detach`) et ouvre le fil où il est parti.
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
                        label: b["label"]?.stringValue ?? b["bus"]?.stringValue ?? "?", espace: b["espace"] != nil)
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

    /// Réponses automatiques d'une session. Le mode direct passe d'abord par une confirmation (RootView).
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
            let n = (try? await db.read { db in try Int.fetchOne(db, sql: "SELECT coalesce(sum(unread), 0) FROM bus_threads") ?? 0 }) ?? 0
            busUnread = n
        }
    }

    /// Aller à la session d'un fil : résolution par le démon, puis ouverture comme depuis la liste (P1).
    func busGo(bus: String, thread: String) {
        Task {
            guard let r = await act("bus.resolve", ["bus": .string(bus), "thread": .string(thread)]),
                  let sid = r["session"]?.stringValue else { return }
            await act("bus.read", ["bus": .string(bus), "thread": .string(thread)])
            if let s = session(sid) { open(s) } else { await act("bus.go", ["bus": .string(bus), "thread": .string(thread), "ask": true]) }
        }
    }

    func showBusThread(bus: String, thread: String) {
        pane = .fils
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

    var active: [BusInfo] { model.busInfos.filter(\.enabled) }
    var current: BusInfo? { active.first { $0.bus == model.busSelected } }

    var body: some View {
        VStack(spacing: 0) {
            if active.isEmpty {
                emptyState
            } else {
                header
                Rectangle().fill(theme.line).frame(height: 1)
                HSplitView {
                    threadList.frame(minWidth: 320, idealWidth: 420)
                    Group {
                        if let sel = model.busThreadSelection, let t = threads.first(where: { $0.id == sel }) {
                            BusThreadDetail(thread: t, info: current)
                        } else {
                            // Même état vide que la fiche d'une session : un symbole, ce qui manque, comment l'obtenir.
                            if threads.isEmpty {
                                EmptyState(symbol: "bubble.left.and.bubble.right", title: "Aucun fil pour l'instant",
                                           message: "Les demandes et réponses échangées sur ce bus apparaîtront ici.") { EmptyView() }
                            } else {
                                EmptyState(symbol: "bubble.left.and.text.bubble.right", title: "Aucun fil choisi",
                                           message: "Choisis un fil dans la liste pour lire ses messages et y répondre.") { EmptyView() }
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
        .confirmationDialog("Lire le bus « \(confirmTeam ?? "") » ?", isPresented: Binding(get: { confirmTeam != nil }, set: { if !$0 { confirmTeam = nil } }),
                            titleVisibility: .visible) {
            Button("Lire ce bus") {
                if let b = confirmTeam { Task { await model.act("bus.enable", ["bus": .string(b), "enabled": true]); model.refreshBus() } }
                confirmTeam = nil
            }
            Button("Annuler", role: .cancel) { confirmTeam = nil }
        } message: {
            Text("Le démon suit le flux avec un consommateur éphémère à lui, jamais celui de l'équipe, et ne garde que ce qui t'est adressé, ce que tu envoies et les diffusions. L'envoi passe par agent-bus-say.sh.")
        }
    }

    // MARK: État vide (document UX §5)

    /// Bus d'équipe (`~/.agent-bus`) : mentionné seulement s'il en existe un ou en mode avancé.
    var showTeam: Bool { AdvancedFeatures.enabled || !model.busInfos.filter { !$0.local }.isEmpty }

    var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 34)).foregroundStyle(theme.muted).accessibilityHidden(true)
            Text("Aucun bus lu").font(Typo.viewTitle)
            Text(showTeam ? "Les fils du bus montrent les messages entre sessions. Lance un bus local sur ce Mac, ou lis un bus d'équipe déclaré dans \(model.busTeamHome)."
                          : "Les fils du bus montrent les messages que tes sessions s'envoient. Lance un bus local sur ce Mac pour qu'elles puissent se parler.")
                .multilineTextAlignment(.center).foregroundStyle(theme.muted).frame(maxWidth: 460)
            HStack {
                Button("Lancer un bus local") {
                    Task { await model.act("bus.enable", ["bus": "local", "enabled": true]); try? await Task.sleep(for: .seconds(1)); model.refreshBus() }
                }
                .disabled(!model.daemonConnected)
                ForEach(model.busInfos.filter { !$0.local && !$0.espace }, id: \.bus) { b in
                    Button("Lire ~/.agent-bus (\(b.bus))") { confirmTeam = b.bus }.disabled(!model.daemonConnected)
                }
                ForEach(model.busInfos.filter(\.espace), id: \.bus) { b in
                    Button("Lire « \(b.label) »") {
                        Task { await model.act("bus.enable", ["bus": .string(b.bus), "enabled": true]); model.refreshBus() }
                    }
                    .disabled(!model.daemonConnected)
                }
            }
            if showTeam && model.busInfos.filter({ !$0.local }).isEmpty {
                Text("Aucun bus d'équipe trouvé dans \(model.busTeamHome)/buses.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: En-tête

    var header: some View {
        HStack(spacing: 10) {
            Picker("Bus", selection: Binding(get: { model.busSelected ?? "" }, set: { model.busSelected = $0; model.busThreadSelection = nil })) {
                ForEach(active, id: \.bus) { b in Text(b.local ? "\(b.bus) (local)" : b.label).tag(b.bus) }
            }
            .frame(width: 200)
            if let c = current {
                let ok = c.status == "connecte"
                Image(systemName: ok ? "checkmark.circle.fill" : (c.status == "injoignable" ? "exclamationmark.triangle.fill" : "pause.circle"))
                    .foregroundStyle(ok ? theme.ok : theme.warn).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(ok ? (c.espace ? "Connecté, chiffré · \(c.identity)" : "Connecté · \(c.identity)")
                         : c.status != "injoignable" ? "Connexion…"
                         : c.espace ? "Espace injoignable ou registre illisible" : "NATS injoignable : messages relus dans inbox.log et sent.log")
                        .font(Typo.secondary).foregroundStyle(theme.text)
                    Text(c.detail.map { "\(c.url) · \($0)" } ?? c.url).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            Spacer()
            Button("Tout marquer lu") {
                if let b = model.busSelected { Task { await model.act("bus.read", ["bus": .string(b)]) } }
            }
            .disabled(threads.allSatisfy { $0.unread == 0 })
            Menu {
                ForEach(model.busInfos, id: \.bus) { b in
                    Button(b.enabled ? "Ne plus lire « \(b.label) »" : "Lire « \(b.label) »") {
                        if !b.enabled && !b.local && !b.espace { confirmTeam = b.bus; return }
                        Task { await model.act("bus.enable", ["bus": .string(b.bus), "enabled": .bool(!b.enabled)]); model.refreshBus() }
                    }
                }
                if !model.busInfos.contains(where: \.local) {
                    Button("Lancer un bus local") { Task { await model.act("bus.enable", ["bus": "local", "enabled": true]); model.refreshBus() } }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).frame(width: 30)
            .accessibilityLabel("Bus lus")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    // MARK: Liste des fils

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
            let rows: [Row] = (try? await db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT bus_id, thread, subject, remote, kind, claimed_by, updated_at, unread,
                      (SELECT count(*) FROM bus_messages m WHERE m.bus_id=t.bus_id AND m.thread=t.thread) AS n
                    FROM bus_threads t WHERE bus_id=? ORDER BY updated_at DESC LIMIT 500
                    """, arguments: [bus])
            }) ?? []
            threads = rows.map { r in
                BusThreadRow(bus: r["bus_id"], thread: r["thread"], subject: r["subject"] ?? "", remote: r["remote"] ?? "", kind: r["kind"] ?? "",
                             claimedBy: r["claimed_by"], updatedAt: r["updated_at"] ?? 0, unread: r["unread"] ?? 0, count: r["n"] ?? 0)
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
        case "fichier": return "fichier"
        case "info": return "info"
        default: return t.claimedBy != nil ? "demande réclamée" : "demande"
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
                        Text("#\(tag) · sans réponse").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    } else {
                        Text("#\(t.thread)").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    }
                    Spacer()
                    Text(Format.ago(t.updatedAt)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                }
                Text(t.subject).font(Typo.secondary.weight(t.unread > 0 ? .semibold : .regular)).foregroundStyle(theme.text).lineLimit(2)
                Text("\(kindLabel) · \(t.count) message\(t.count > 1 ? "s" : "")" + (t.unread > 0 ? " · \(t.unread) non lu\(t.unread > 1 ? "s" : "")" : ""))
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(t.unread > 0 ? "non lu, " : "")\(kindLabel), \(t.remote), \(t.subject)")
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
    /// Brouillon rédigé automatiquement à l'arrivée du dernier message (`BusAutoReply`, mode brouillon).
    @State private var autoDraft: AutoDraft?
    @State private var autoRunning = false

    struct AutoDraft: Equatable { var id: Int64; var text: String; var session: String; var cost: Double? }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(thread.subject).font(Typo.viewTitle).foregroundStyle(theme.text).lineLimit(2).textSelection(.enabled)
                    if let tag = thread.openedBy {
                        Text("Écrit par ta session \(tag) à \(thread.remote) · sans réponse pour l'instant")
                            .font(Typo.secondary).foregroundStyle(theme.muted)
                    } else {
                        Text("Fil #\(thread.thread) · avec \(thread.remote)" + (thread.claimedBy.map { " · réclamé par \($0.prefix(8))" } ?? ""))
                            .font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                }
                Spacer()
                Button("Aller à la session") { model.busGo(bus: thread.bus, thread: thread.thread) }
                    .disabled(!model.daemonConnected)
                Button("Marquer lu") { Task { await model.act("bus.read", ["bus": .string(thread.bus), "thread": .string(thread.thread)]) } }
                    .disabled(thread.unread == 0)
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

    var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Répondre à \(thread.remote)").font(Typo.secondary).foregroundStyle(theme.muted)
                Spacer()
                TextField("Portée", text: $scope, prompt: Text("portée (slug, facultatif)")).frame(width: 190)
                    .accessibilityLabel("Portée de la réponse")
            }
            TextEditor(text: $reply).font(Typo.body).frame(minHeight: 60, maxHeight: 120)
                .scrollContentBackground(.hidden).background(theme.panel)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.line))
                .accessibilityLabel("Texte de la réponse")
            HStack {
                if let o = outcome {
                    Image(systemName: o.ok ? "checkmark.circle" : "xmark.octagon").foregroundStyle(o.ok ? theme.ok : theme.bad).accessibilityHidden(true)
                    Text(o.text).font(Typo.monoSmall).foregroundStyle(o.ok ? theme.muted : theme.bad).textSelection(.enabled).lineLimit(6)
                }
                Spacer()
                Text("\(reply.count) / 4000").font(Typo.monoSmall).foregroundStyle(reply.count > 4000 ? theme.bad : theme.muted)
                Button(drafting ? "Rédaction…" : "Brouillon par la session") { draft() }
                    .help("La session rattachée au fil rédige une réponse depuis son contexte, sans être réveillée. Rien ne part : tu relis, puis tu envoies.")
                    .disabled(drafting || sending || !model.daemonConnected)
                Button(sending ? "Envoi…" : "Envoyer") { send() }
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(sending || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.daemonConnected)
            }
            if info?.scripts == false && info?.local == false {
                Text("agent-bus-say.sh introuvable : envoi impossible sur ce bus.").font(Typo.secondary).foregroundStyle(theme.bad)
            }
        }
        .padding(12)
    }

    var autoBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: autoRunning ? "ellipsis.bubble" : "text.bubble").foregroundStyle(theme.accent).accessibilityHidden(true)
            if let a = autoDraft, !autoRunning {
                let cost = TaskLabels.cost(a.cost).map { " · " + L(format: "%@ au tarif API", $0) } ?? ""
                Text("Brouillon automatique de « \(model.session(a.session)?.title ?? String(a.session.prefix(8))) »\(cost)").font(Typo.secondary).foregroundStyle(theme.text)
                Spacer()
                Button("Reprendre") {
                    reply = a.text
                    outcome = (true, "Brouillon automatique repris : relis-le avant d'envoyer.")
                    mark(a.id, BusAutoReply.Status.used)
                }
                .help("Met le brouillon dans la zone de réponse, à la place du texte en cours. Rien ne part.")
                Button("Écarter") { mark(a.id, BusAutoReply.Status.dismissed) }
            } else {
                Text("La session du fil rédige un brouillon de réponse…").font(Typo.secondary).foregroundStyle(theme.muted)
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

    /// Brouillon rédigé par la session du fil (`bus.draft`) : il remplace le texte en cours, rien n'est envoyé.
    func draft() {
        drafting = true
        outcome = nil
        Task {
            let r = await model.act("bus.draft", ["bus": .string(thread.bus), "thread": .string(thread.thread)],
                                    onRefused: { msg in outcome = (false, msg) })
            drafting = false
            guard let r, let text = r["draft"]?.stringValue else { return }
            reply = text
            let cost = TaskLabels.cost(r["cost_usd"]?.doubleValue).map { " · " + L(format: "%@ au tarif API", $0) } ?? ""
            outcome = (true, "Brouillon de la session \((r["session"]?.stringValue ?? "?").prefix(8))\(cost) : relis-le avant d'envoyer.")
        }
    }

    func send() {
        sending = true
        outcome = nil
        var p: [String: JSONValue] = ["bus": .string(thread.bus), "to": .string(thread.remote), "text": .string(reply), "thread": .string(thread.thread)]
        if !scope.isEmpty { p["scope"] = .string(scope) }
        Task {
            // Le refus du script s'affiche tel quel, sous le champ : le texte reste en place pour être corrigé.
            let r = await model.act("bus.send", p, onRefused: { msg in outcome = (false, msg) })
            sending = false
            if let r {
                outcome = (true, r["output"]?.stringValue ?? "envoyé")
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
            // Table absente tant que le démon n'a pas migré : pas de bandeau.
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
                    Text(Format.ago(m.ts)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                }
                Text(m.text).font(Typo.body).foregroundStyle(theme.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(mine ? "envoyé" : "reçu"), de \(m.sender) à \(m.recipient), séquence \(m.seq) : \(m.text)")
            // Envoi annoncé (session ou fichier) : on le reprend d'ici.
            if !mine, let ref = EnvoiRef.from(bus: bus, text: m.text) {
                Button(ref.session ? "Reprendre la session…" : "Enregistrer le fichier…") { model.receiveTarget = ref }
                    .themedButton().disabled(!model.daemonConnected)
            }
            // Invitation dans la salle d'un collègue : elle se traite dans Salles.
            if !mine, bus.hasPrefix("espace-"), RoomRemote.parse(m.text)?.marker.verb == .invitation {
                Button("Voir l'invitation dans Salles") { model.pane = .salles }.themedButton()
            }
        }
        .padding(10)
        .contextMenu {
            // Un message de chez moi rangé dans la conversation d'une autre : on le sort à la main.
            if mine, m.recipient != "all" {
                Button("Sortir dans un nouveau fil") { model.detachBusMessage(bus: bus, m) }.disabled(!model.daemonConnected)
            }
        }
        // En sombre, sans contour : un message reçu en `panel`, le mien un cran au-dessus, pour qu'aucun ne soit un creux.
        .background(RoundedRectangle(cornerRadius: 8).fill(theme.isDark ? (mine ? theme.raise : theme.panel)
                                                                        : (mine ? theme.panel : theme.side)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.cardLine))
    }
}
