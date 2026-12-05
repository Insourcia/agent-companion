import AgtCore
import AgtQuota
import SwiftUI

/// A process tree that a closed session left running (`leftovers.list`), as the views show it.
struct LeftoverItem: Identifiable, Equatable {
    var pid: Int32
    var name: String
    var command: String
    var memory: Int64
    var start: Int
    var ports: [Int]
    var members: Int
    var id: Int32 { pid }

    init(_ v: JSONValue) {
        pid = Int32(truncatingIfNeeded: v["pid"]?.intValue ?? 0)
        name = v["name"]?.stringValue ?? "?"
        command = v["command"]?.stringValue ?? name
        memory = v["memory_bytes"]?.intValue ?? 0
        start = Int(v["start_sec"]?.intValue ?? 0)
        ports = (v["ports"]?.arrayValue ?? []).compactMap { $0.intValue.map(Int.init) }
        members = v["members"]?.arrayValue?.count ?? 0
    }
}

struct LeftoverGroup: Identifiable, Equatable {
    var sessionID: String?
    var title: String?
    var state: String
    var memory: Int64
    var processes: [LeftoverItem]
    var id: String { sessionID ?? "unknown" }

    init(_ v: JSONValue) {
        sessionID = v["session_id"]?.stringValue
        title = v["title"]?.stringValue
        state = v["state"]?.stringValue ?? "unknown"
        memory = v["memory_bytes"]?.intValue ?? 0
        processes = (v["processes"]?.arrayValue ?? []).map(LeftoverItem.init)
    }

    var name: String { title ?? sessionID.map { String($0.prefix(8)) } ?? L("Unknown session") }

    var stateLabel: String? {
        switch state {
        case "asleep": L("asleep")
        case "open": L("open again")
        case "closed": L("ended")
        default: nil
        }
    }
}

struct LeftoverSnapshot: Equatable {
    var groups: [LeftoverGroup] = []
    var count = 0
    var memory: Int64 = 0
    var autoClean = false
    var delayMinutes = 10.0

    init() {}
    init(_ r: JSONValue) {
        groups = (r["groups"]?.arrayValue ?? []).map(LeftoverGroup.init)
        count = Int(r["count"]?.intValue ?? 0)
        memory = r["memory_bytes"]?.intValue ?? 0
        autoClean = r["settings"]?["auto_clean"]?.boolValue ?? false
        delayMinutes = r["settings"]?["delay_minutes"]?.doubleValue ?? 10
    }
}

/// Performance view: what closed sessions left running, by session, with the memory each group holds and buttons
/// to stop one process, one session's processes, or all of them.
struct LeftoversCard: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    @State private var snap: LeftoverSnapshot?
    @State private var busy = false
    @State private var confirmAll = false
    @State private var freed: String?

    var body: some View {
        Group {
            if let snap, snap.count > 0 {
                card(snap)
            } else if snap != nil {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle").foregroundStyle(theme.ok).accessibilityHidden(true)
                    Text(freed.map { L(format: "Nothing left running by closed sessions. %@", $0) } ?? L("Nothing left running by closed sessions."))
                    Spacer()
                    Button("Settings…") { model.settingsRequest = "leftovers" }.buttonStyle(.link)
                }
                .font(Typo.secondary).foregroundStyle(theme.muted)
            } else {
                Color.clear.frame(height: 0)
            }
        }
        // The daemon's scan runs every 5 s; reading its result every 30 s is enough while the view is shown.
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func load() async {
        guard let r = try? await model.client.call("leftovers.list") else { return }
        snap = LeftoverSnapshot(r)
    }

    func stop(_ params: [String: JSONValue]) {
        busy = true
        Task {
            if let r = await model.act("leftovers.kill", params) {
                let bytes = r["freed_bytes"]?.intValue ?? 0
                freed = bytes > 0 ? L(format: "%@ freed.", Format.bytes(bytes)) : nil
            }
            await load()
            busy = false
            try? await Task.sleep(for: .seconds(10))
            freed = nil
        }
    }

    func card(_ s: LeftoverSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Left running by closed sessions").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(s.count == 1 ? L("Stop it") : L(format: "Stop all %lld", Int64(s.count))) { confirmAll = true }
                    .disabled(busy)
            }
            Text(summary(s)).font(.system(size: 12)).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
            ForEach(s.groups) { g in group(g) }
            HStack(spacing: 6) {
                Text(s.autoClean ? L(format: "Auto-clean on: stopped after %@ left behind.", PressureTable.delay(s.delayMinutes / 60))
                                 : L("Auto-clean off: nothing is stopped unless you click."))
                Button("Settings…") { model.settingsRequest = "leftovers" }.buttonStyle(.link)
            }
            .font(.system(size: 11)).foregroundStyle(theme.muted)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
        .confirmationDialog(s.count == 1 ? L("Stop this process?") : L(format: "Stop these %lld processes?", Int64(s.count)),
                            isPresented: $confirmAll) {
            Button(L("Stop"), role: .destructive) { stop(["all": true]) }
        } message: {
            Text(L(format: "They hold %@. Protected processes are not listed and keep running.", Format.bytes(s.memory)))
        }
    }

    func summary(_ s: LeftoverSnapshot) -> String {
        let held = s.count == 1 ? L(format: "%@ held by 1 process that a closed session left running.", Format.bytes(s.memory))
                                : L(format: "%@ held by %lld processes that closed sessions left running.", Format.bytes(s.memory), Int64(s.count))
        return freed.map { held + " " + $0 } ?? held
    }

    func group(_ g: LeftoverGroup) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let sid = g.sessionID, g.title != nil {
                    Button(g.name) { open(sid) }.buttonStyle(.plain).foregroundStyle(theme.text).lineLimit(1)
                        .help("Open the session's page")
                } else {
                    Text(g.name).foregroundStyle(theme.text).lineLimit(1)
                }
                if let st = g.stateLabel { Text(st).font(.system(size: 11)).foregroundStyle(theme.muted) }
                Text(Format.bytes(g.memory)).font(Typo.numbers).foregroundStyle(theme.muted)
                Spacer()
                if g.processes.count > 1 {
                    Button(L(format: "Stop these %lld", Int64(g.processes.count))) { stop(["session": .string(g.sessionID ?? "unknown")]) }
                        .controlSize(.small).disabled(busy)
                }
            }
            .font(.system(size: 12, weight: .medium))
            ForEach(g.processes) { p in row(p) }
        }
        .padding(.top, 4)
    }

    func row(_ p: LeftoverItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(p.command).font(Typo.monoSmall).foregroundStyle(theme.text).lineLimit(1).truncationMode(.middle)
                    .help(p.command)
                Text(detail(p)).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(Format.bytes(p.memory)).font(Typo.numbers).foregroundStyle(theme.text).frame(width: 70, alignment: .trailing)
            Button("Stop") { stop(["pid": .int(Int64(p.pid))]) }.controlSize(.small).disabled(busy)
                .help(p.members > 0 ? L("Stops this process and the ones it started.") : L("Stops this process."))
        }
        .padding(.leading, 12)
    }

    /// "pid 4123 · 2 h 05 · port 5173 · +3 processes".
    func detail(_ p: LeftoverItem) -> String {
        var parts = [L(format: "pid %lld", Int64(p.pid)), QuotaText.duration(Date().timeIntervalSince1970 - Double(p.start))]
        if !p.ports.isEmpty {
            parts.append(p.ports.count == 1 ? L(format: "port %lld", Int64(p.ports[0]))
                                            : L(format: "ports %@", p.ports.map(String.init).joined(separator: ", ")))
        }
        if p.members > 0 { parts.append(p.members == 1 ? L("+1 process") : L(format: "+%lld processes", Int64(p.members))) }
        return parts.joined(separator: " · ")
    }

    func open(_ sid: String) {
        model.pane = .sessions
        model.scope = .all
        model.filterText = ""
        model.selection = [sid]
        model.detailTab = .card
    }
}

/// Settings › Leftover processes: auto-clean and protected words.
struct LeftoverSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var autoClean = false
    @State private var delay = 10.0
    @State private var words: [String] = []
    @State private var defaults: [String] = []
    @State private var newWord = ""
    @State private var loaded = false
    @State private var now: LeftoverSnapshot?
    @State private var history: (stops: Int, bytes: Int64)?
    @State private var message: SettingsMessage?

    static let delays: [Double] = [1, 5, 10, 30, 60, 120, 360, 1440]

    var body: some View {
        Form {
            Section {
                Toggle("Stop them automatically", isOn: $autoClean)
                Picker("After", selection: $delay) {
                    ForEach(Self.delays + (Self.delays.contains(delay) ? [] : [delay]), id: \.self) { d in
                        Text(PressureTable.delay(d / 60)).tag(d)
                    }
                }
                .disabled(!autoClean)
                Text(autoClean ? L("Each process is stopped once it has been left behind this long. What a session open again left before is kept: stop it by hand.")
                               : L("Off: nothing is stopped unless you click Stop in Performance."))
                    .font(Typo.secondary).foregroundStyle(.secondary)
            } header: {
                SectionHeading("Auto-clean", "Dev servers, watchers, browsers and scripts that closed sessions left running. Each one gets SIGTERM, then SIGKILL after 3 seconds.")
            }

            Section {
                ForEach(words, id: \.self) { w in
                    HStack {
                        Text(w).font(Typo.mono)
                        Spacer()
                        Button { save(unprotect: [w]) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove").accessibilityLabel(Text(L(format: "Remove %@", w)))
                    }
                }
                HStack {
                    TextField("Add a word", text: $newWord).onSubmit(add)
                    Button("Add", action: add).disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if words != defaults {
                    Button("Restore the default list") { save(protected: defaults) }.buttonStyle(.link)
                }
            } header: {
                SectionHeading("Protected words", "A process whose command line contains one of these words is never listed or stopped, by hand or automatically. Case is ignored.")
            }

            Section {
                if let n = now {
                    Text(n.count == 0 ? L("Nothing left running by closed sessions.")
                         : n.count == 1 ? L(format: "1 process holds %@.", Format.bytes(n.memory))
                         : L(format: "%lld processes hold %@.", Int64(n.count), Format.bytes(n.memory)))
                } else {
                    Text("Reading…").foregroundStyle(.secondary)
                }
                if let h = history, h.stops > 0 {
                    Text(L(format: "Stopped over 14 days: %lld, %@ freed.", Int64(h.stops), Format.bytes(h.bytes)))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Details and Stop buttons: Performance. Command line: agco leftovers.").font(Typo.secondary).foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Performance") { model.pane = .performance }.buttonStyle(.link)
                }
            } header: {
                SectionHeading("Right now", "What closed sessions have left running at this moment.")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onChange(of: autoClean) { _, v in if loaded { save(autoClean: v) } }
        .onChange(of: delay) { _, v in if loaded { save(delay: v) } }
        .settingsToast($message)
    }

    func apply(_ v: JSONValue) {
        autoClean = v["auto_clean"]?.boolValue ?? false
        delay = v["delay_minutes"]?.doubleValue ?? 10
        words = v["protected"]?.stringArray ?? []
        defaults = v["default_protected"]?.stringArray ?? defaults
    }

    func load() {
        Task {
            guard let r = try? await model.client.call("leftovers.list") else { return }
            if let s = r["settings"] { apply(s) }
            now = LeftoverSnapshot(r)
            if let h = try? await model.client.call("leftovers.history") {
                let rows = h.arrayValue ?? []
                history = (rows.count, rows.reduce(0) { $0 + ($1["freed_bytes"]?.intValue ?? 0) })
            }
            // The values just read must not be written back by `onChange`.
            try? await Task.sleep(for: .milliseconds(50))
            loaded = true
        }
    }

    func add() {
        let w = newWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty else { return }
        newWord = ""
        save(protect: [w])
    }

    func save(autoClean a: Bool? = nil, delay d: Double? = nil, protected: [String]? = nil, protect: [String] = [], unprotect: [String] = []) {
        var p: [String: JSONValue] = [:]
        if let a { p["auto_clean"] = .bool(a) }
        if let d { p["delay_minutes"] = .double(d) }
        if let protected { p["protected"] = .array(protected.map { .string($0) }) }
        if !protect.isEmpty { p["protect"] = .array(protect.map { .string($0) }) }
        if !unprotect.isEmpty { p["unprotect"] = .array(unprotect.map { .string($0) }) }
        Task {
            guard let r = await model.act("leftovers.settings", p, onRefused: { message = .failure($0) }) else { return }
            loaded = false
            apply(r)
            try? await Task.sleep(for: .milliseconds(50))
            loaded = true
        }
    }
}
