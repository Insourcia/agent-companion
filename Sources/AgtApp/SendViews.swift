import AgtCore
import AppKit
import SwiftUI

/// Sending a session to a colleague and receiving it (ticket "App : envoyer et reprendre une session"): review of
/// what is sent (masked secrets, git state), then on the colleague's side, resuming in their profile and their clone.
struct SendTarget: Identifiable { let id: String }

/// Transfer announced by a bus message (`envoi:<id>`).
struct SendRef: Identifiable, Hashable {
    var bus: String
    var id: String
    var session: Bool

    /// Transfer announced by this message, on a space team.
    static func from(bus: String, text: String) -> SendRef? {
        guard bus.hasPrefix("espace-"), let id = SendPointer.parse(text) else { return nil }
        return SendRef(bus: bus, id: id, session: text.hasPrefix("session «"))
    }
}

struct SendFinding: Decodable, Hashable { var kind: String; var excerpt: String }

struct SendPrep: Decodable {
    struct GitInfo: Decodable {
        var root: String; var remote: String?; var branch: String?; var upstream: String?; var contained_in: String?
        var ahead: Int; var pushed: Bool; var modified: [String]; var modified_count: Int
    }
    struct Team: Decodable, Hashable { var bus: String; var name: String; var members: [String] }
    var preparation: String
    var title: String
    var in_progress: Bool
    var size: Int64
    var files: Int
    var git: GitInfo?
    var masked: [SendFinding]
    var masked_count: Int
    var doubtful: [SendFinding]
    var doubtful_count: Int
    var teams: [Team]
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

    var team: SendPrep.Team? { prep?.teams.first { $0.bus == bus } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(prep.map { L(format: "Send “%@” to a colleague", $0.title) } ?? L("Send the session to a colleague")).font(.title3.weight(.semibold))
            Text("The transcript is encrypted for your colleague's Macs and sent with the branch and the last commit. No repository file is sent: the code goes through git. Your colleague resumes it under their own Claude account.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if let sent {
                Label(sent, systemImage: "checkmark.circle").foregroundStyle(theme.text)
            } else if let p = prep {
                // Content height, capped: a short review leaves no empty space below it.
                ScrollView {
                    review(p).frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { reviewHeight = $0 }
                }
                .frame(height: min(max(reviewHeight, 40), 380))
                Divider()
                destination(p)
            } else if error == nil {
                HStack { ProgressView().controlSize(.small); Text("Reviewing the transcript…").foregroundStyle(.secondary) }
            }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if sent != nil {
                    Button("Close") { dismiss() }.themedButton(primary: true).keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Send") { send() }.themedButton(primary: true).keyboardShortcut(.defaultAction)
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
            Text(L(format: "%lld file(s), %@", Int64(p.files), ByteCountFormatter.string(fromByteCount: p.size, countStyle: .file)))
                .font(Typo.secondary).foregroundStyle(.secondary)
            if p.in_progress {
                Text("Session in progress: the transcript is sent as it is now.").font(Typo.secondary).foregroundStyle(.orange)
            }
            gitPart(p.git)
            if p.masked_count == 0 && p.doubtful_count == 0 && !maskDoubtful {
                Text("No secret or suspicious string found in the transcript.").font(Typo.secondary).foregroundStyle(.secondary)
            }
            if p.masked_count > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L(format: "%lld secret(s) masked", Int64(p.masked_count))).font(Typo.body.weight(.semibold))
                    if !p.masked.isEmpty { findings(p.masked, label: L("Show what is masked")) }
                }
            }
            if p.doubtful_count > 0 || maskDoubtful {
                VStack(alignment: .leading, spacing: 4) {
                    Text(maskDoubtful ? L(format: "%lld suspicious string(s), masked too", Int64(p.doubtful_count))
                                      : L(format: "%lld suspicious string(s), left as is", Int64(p.doubtful_count)))
                        .font(Typo.body.weight(.semibold))
                    Toggle("Mask suspicious strings too", isOn: $maskDoubtful).toggleStyle(.checkbox)
                        .onChange(of: maskDoubtful) { _, _ in Task { await prepare() } }
                        .disabled(busy)
                    if !p.doubtful.isEmpty { findings(p.doubtful, label: L("Show suspicious strings")) }
                }
            }
        }
    }

    @ViewBuilder
    func gitPart(_ g: SendPrep.GitInfo?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let g {
                Text(L(format: "Repository %@, branch %@", g.remote ?? L("no remote"), g.branch ?? L("detached"))).textSelection(.enabled)
                if g.pushed, let c = g.contained_in, c != g.upstream {
                    Text(L(format: "Last commit already on the remote branch %@: your colleague fetches that one.", c))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
                if !g.pushed {
                    HStack {
                        Text(g.upstream == nil ? L("Branch never pushed: your colleague won't be able to fetch it.")
                                            : L(format: "%lld commit(s) not pushed yet.", Int64(g.ahead)))
                            .font(Typo.secondary).foregroundStyle(.orange)
                        Spacer()
                        if g.remote != nil, g.branch != nil { Button("Push the branch") { push() }.disabled(busy) }
                    }
                }
                if g.modified_count > 0 {
                    Text(L(format: "%lld modified file(s) not committed: they are not sent.", Int64(g.modified_count)))
                        .font(Typo.secondary).foregroundStyle(.orange)
                    DisclosureGroup("Show the files") {
                        Text(g.modified.joined(separator: "\n")).font(Typo.monoSmall).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(Typo.secondary)
                }
            } else {
                Text("Folder outside a git repository: your colleague will choose where to resume the session.").font(Typo.secondary).foregroundStyle(.secondary)
            }
        }
    }

    func findings(_ f: [SendFinding], label: String) -> some View {
        DisclosureGroup(label) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(f, id: \.self) { x in
                    Text(verbatim: L(format: "%@: %@", x.kind, x.excerpt)).font(Typo.monoSmall).foregroundStyle(.secondary).textSelection(.enabled)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.font(Typo.secondary)
    }

    @ViewBuilder
    func destination(_ p: SendPrep) -> some View {
        if p.teams.isEmpty {
            Text("No reachable team: join one in Settings › Team.").font(Typo.secondary).foregroundStyle(.orange)
        } else {
            Form {
                if p.teams.count > 1 {
                    Picker("Team", selection: $bus) { ForEach(p.teams, id: \.bus) { Text($0.name).tag($0.bus) } }
                        .onChange(of: bus) { _, _ in to = "" }
                }
                Picker("Recipient", selection: $to) {
                    Text("Choose…").tag("")
                    ForEach(team?.members ?? [], id: \.self) { Text($0).tag($0) }
                }
                TextField("Note for your colleague", text: $note, prompt: Text("optional"))
            }
            .formStyle(.columns)
        }
    }

    func prepare() async {
        busy = true; defer { busy = false }
        error = nil
        do {
            let r = try await model.client.call("send.prepare", ["session": .string(sessionID), "mask_doubtful": .bool(maskDoubtful)])
            let p = try r.decode(SendPrep.self)
            prep = p
            if !p.teams.contains(where: { $0.bus == bus }) { bus = p.teams.first?.bus ?? ""; to = "" }
        } catch {
            self.error = Self.message(error)
        }
    }

    func push() {
        Task {
            busy = true
            let r = await model.act("send.push", ["session": .string(sessionID)]) { self.error = $0 }
            busy = false
            if r != nil { await prepare() }
        }
    }

    func send() {
        guard let p = prep else { return }
        Task {
            busy = true; defer { busy = false }
            var params: [String: JSONValue] = ["preparation": .string(p.preparation), "bus": .string(bus), "to": .string(to)]
            if !note.trimmingCharacters(in: .whitespaces).isEmpty { params["note"] = .string(note) }
            if await model.act("send.send", params, onRefused: { self.error = $0 }) != nil {
                sent = L(format: "Sent to %@. Your colleague finds it in the team bus thread.", to)
            }
        }
    }

    static func message(_ e: Error) -> String {
        if case AgtClient.Failure.remote(let r) = e { return r.message }
        return "\(e)"
    }
}

struct SendInfo: Decodable {
    struct Session: Decodable {
        struct GitRef: Decodable { var remote: String; var commit: String; var pushed: Bool; var subfolder: String; var branch: String?; var from_home: String? }
        var id: String; var title: String?; var origin_folder: String; var masked: Int; var size: Int64; var files: Int
        var git: GitRef?; var already_here: [String]
    }
    struct Profile: Decodable, Hashable { var folder: String; var name: String }
    var id: String
    var type: String
    var name: String
    var from: String
    var note: String?
    var size: Int64?
    var session: Session?
    var folders: [String]?
    var suggestion: String?
    var profiles: [Profile]?
}

struct ReceivedSend: Decodable { var type: String; var command: String?; var path: String?; var session: String? }

struct ReceiveSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    let ref: SendRef
    @State private var info: SendInfo?
    @State private var received: ReceivedSend?
    @State private var error: String?
    @State private var busy = false
    @State private var profile = ""
    /// `clone:<chemin>`, `cloner` or `autre`.
    @State private var choice = ""
    @State private var cloneTo = ""
    @State private var other = ""
    @State private var notes: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text((info.map { $0.type == "session" } ?? ref.session) ? L("Resume a received session") : L("File received")).font(.title3.weight(.semibold))
            Divider()
            if let r = received {
                done(r)
            } else if let i = info {
                if let s = i.session { sessionPart(i, s) } else { filePart(i) }
            } else if error == nil {
                HStack { ProgressView().controlSize(.small); Text("Opening the send…").foregroundStyle(.secondary) }
            }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if received != nil || info == nil {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    if info?.session != nil {
                        Button("Use") { resume() }.themedButton(primary: true).keyboardShortcut(.defaultAction).disabled(busy || !canResume)
                    } else {
                        Button("Save As…") { saveAs() }.disabled(busy)
                        Button("Save to Downloads") { save(nil) }.themedButton(primary: true).keyboardShortcut(.defaultAction).disabled(busy)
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
    func sessionPart(_ i: SendInfo, _ s: SendInfo.Session) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(format: "Session “%@”, sent by %@", s.title ?? i.name, i.from)).font(Typo.body.weight(.semibold))
            if let n = i.note { Text(n).textSelection(.enabled) }
            if let g = s.git {
                Text(L(format: "Repository %@, %@", g.remote, g.branch.map { L(format: "branch %@", $0) } ?? L("branch not pushed by the sender")))
                    .font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text(L(format: "%lld file(s), %@ · %lld secret(s) masked by the sender", Int64(s.files),
                   ByteCountFormatter.string(fromByteCount: s.size, countStyle: .file), Int64(s.masked)))
                .font(Typo.secondary).foregroundStyle(.secondary)
            if !s.already_here.isEmpty {
                Text(L(format: "Already on this Mac (%@): the copy in the chosen profile will be completed.", s.already_here.joined(separator: ", ")))
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
        }
        Form {
            Picker("Profile", selection: $profile) {
                Text("Choose…").tag("")
                ForEach(i.profiles ?? [], id: \.self) { Text($0.name).tag($0.folder) }
            }
            Picker("Folder", selection: $choice) {
                ForEach(i.folders ?? [], id: \.self) { Text(Self.short($0)).tag("clone:\($0)") }
                if s.git != nil { Text("Clone the repository…").tag("cloner") }
                Text("Other folder…").tag("autre")
            }
            .pickerStyle(.radioGroup)
            if choice == "cloner" {
                HStack {
                    TextField("Clone into", text: $cloneTo).font(Typo.mono)
                    Button("Choose…") { if let u = pick(L("Clone Here")) { cloneTo = u.appendingPathComponent((cloneTo as NSString).lastPathComponent).path } }
                }
            } else if choice == "autre" {
                HStack {
                    Text(other.isEmpty ? L("no folder chosen") : Self.short(other)).font(Typo.mono).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") { if let u = pick(L("Resume Here")) { other = u.path } }
                }
            }
        }
        .formStyle(.columns)
        if s.git != nil, choice == "autre" {
            Text("The folder must be a clone of the same repository.").font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    func filePart(_ i: SendInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(format: "“%@”, sent by %@", i.name, i.from)).font(Typo.body.weight(.semibold))
            if let t = i.size { Text(ByteCountFormatter.string(fromByteCount: t, countStyle: .file)).font(Typo.secondary).foregroundStyle(.secondary) }
            if let n = i.note { Text(n).textSelection(.enabled) }
        }
    }

    @ViewBuilder
    func done(_ r: ReceivedSend) -> some View {
        if let c = r.command {
            Text("Session resumed on this Mac.").font(Typo.body.weight(.semibold))
            ForEach(notes, id: \.self) { Text("git : " + $0).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled) }
            Text(c).font(Typo.monoSmall).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Copy command") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c, forType: .string) }
                if let sid = r.session { Button("Open in the Terminal") { Task { await model.act("sessions.open", ["id": .string(sid)], onRefused: { self.error = $0 }) } } }
            }
        } else if let path = r.path {
            Text("File saved.").font(Typo.body.weight(.semibold))
            Text(Self.short(path)).font(Typo.mono).textSelection(.enabled)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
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
            let all = try await model.client.call("send.received", .object([:]))
            if let r = all[ref.id], let rec = try? r.decode(ReceivedSend.self) { received = rec; return }
            let r = try await model.client.call("send.open", ["bus": .string(ref.bus), "id": .string(ref.id)])
            let i = try r.decode(SendInfo.self)
            info = i
            if let ps = i.profiles, ps.count == 1 { profile = ps[0].folder }
            cloneTo = i.suggestion ?? ""
            if let first = i.folders?.first { choice = "clone:\(first)" } else { choice = i.session?.git != nil ? "cloner" : "autre" }
        } catch {
            self.error = SendSessionSheet.message(error)
        }
    }

    func resume() {
        Task {
            busy = true; defer { busy = false }
            error = nil
            let p: [String: JSONValue] = ["bus": .string(ref.bus), "id": .string(ref.id), "profile": .string(profile), "folder": .string(folder),
                                          "clone": .bool(choice == "cloner"), "open": true]
            guard let r = await model.act("send.resume", p, onRefused: { self.error = $0 }) else { return }
            notes = r["git"]?.stringArray ?? []
            if let e = r["open_error"]?.stringValue { error = L(format: "Session imported, but the terminal did not open: %@", e) }
            received = ReceivedSend(type: "session", command: r["command"]?.stringValue, path: nil, session: r["session"]?.stringValue)
        }
    }

    func saveAs() {
        let p = NSSavePanel()
        p.nameFieldStringValue = info?.name ?? ""
        p.canCreateDirectories = true
        guard p.runModal() == .OK, let u = p.url else { return }
        // The panel already asked whether to replace: free the spot.
        if FileManager.default.fileExists(atPath: u.path) { try? FileManager.default.trashItem(at: u, resultingItemURL: nil) }
        save(u.path)
    }

    func save(_ destination: String?) {
        Task {
            busy = true; defer { busy = false }
            error = nil
            var p: [String: JSONValue] = ["bus": .string(ref.bus), "id": .string(ref.id)]
            if let destination { p["destination"] = .string(destination) }
            guard let r = await model.act("send.receive", p, onRefused: { self.error = $0 }) else { return }
            received = ReceivedSend(type: "fichier", command: nil, path: r["path"]?.stringValue, session: nil)
        }
    }
}
