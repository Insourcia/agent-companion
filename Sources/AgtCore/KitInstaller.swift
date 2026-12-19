import Foundation

/// What a member chooses to install from their team's kit. Nothing is installed unless they checked it.
public struct KitChoice: Codable, Equatable, Sendable {
    public var settings: Bool
    public var claudeMd: Bool
    public var plugins: [String]
    public var skills: [String]
    /// Claude Code configuration folders (`~/.claude`, `~/.claude-2`…) to install into.
    public var profiles: [String]

    public init(settings: Bool = false, claudeMd: Bool = false, plugins: [String] = [], skills: [String] = [], profiles: [String] = []) {
        self.settings = settings; self.claudeMd = claudeMd; self.plugins = plugins; self.skills = skills; self.profiles = profiles
    }

    public static let none = KitChoice()
    public var isEmpty: Bool { !settings && !claudeMd && plugins.isEmpty && skills.isEmpty }
}

/// What the kit placed on this Mac, to update or remove it without touching the rest.
public struct KitInstallState: Codable, Equatable, Sendable {
    public var version = 0
    public var digest = ""
    public var choice = KitChoice.none
    public var installedAt: Int64 = 0
    /// settings.json (real path) → what the shared layer added to it.
    public var settingsLayers: [String: [KitSettingsChange]] = [:]
    /// CLAUDE.md files (real path) that import the shared CLAUDE.md.
    public var claudeMdFiles: [String] = []
    /// Configuration folder (real path) → plugin → installed served version.
    public var plugins: [String: [String: String]] = [:]
    /// Skill → installed `npx skills` source.
    public var skills: [String: String] = [:]
    /// Profile settings kept because they differed from the shared layer (`profil : clé`).
    public var conflicts: [String] = []
    /// Last published version reported by a notification.
    public var notifiedVersion: Int?

    public init() {}
    public var isInstalled: Bool { version > 0 }
}

/// Outcome of an installation: what was done, what failed (the rest carried on).
public struct KitApplyReport: Codable, Equatable, Sendable {
    public var done: [String] = []
    public var errors: [String] = []
    public var conflicts: [String] = []
    public var restartNeeded = false
}

/// External commands: `claude plugin …` and `npx skills …`. Replaceable in tests.
public struct KitTools: Sendable {
    public var claude: String?
    public var npx: String?
    public var home: URL
    public var run: @Sendable (_ exe: String, _ args: [String], _ env: [String: String], _ timeout: TimeInterval) -> (Int32, String)

    public init(claude: String?, npx: String?, home: URL,
                run: @escaping @Sendable (String, [String], [String: String], TimeInterval) -> (Int32, String) = KitTools.runProcess) {
        self.claude = claude; self.npx = npx; self.home = home; self.run = run
    }

    /// Binaries found in the usual locations (the daemon does not have a terminal's PATH).
    public static func detect(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> KitTools {
        func find(_ candidates: [String]) -> String? { candidates.first { FileManager.default.isExecutableFile(atPath: $0) } }
        let h = home.path
        return KitTools(claude: find(["\(h)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(h)/.claude/local/claude"]),
                        npx: find(["/opt/homebrew/bin/npx", "/usr/local/bin/npx", "\(h)/.volta/bin/npx"]), home: home)
    }

    public static let runProcess: @Sendable (String, [String], [String: String], TimeInterval) -> (Int32, String) = { exe, args, extra, timeout in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        let dir = (exe as NSString).deletingLastPathComponent
        env["PATH"] = ([dir] + (env["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"])
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ":")
        for (k, v) in extra { env[k] = v }
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        let reader = PipeReader(out.fileHandleForReading)
        do { try p.run() } catch { return (-1, L(format: "%@ not found or not executable: %@", exe, "\(error)")) }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); p.waitUntilExit(); return (-2, L(format: "timed out (%lld s): %@", Int(timeout), reader.text())) }
        p.waitUntilExit()
        return (p.terminationStatus, reader.text())
    }
}

/// Reads a process's output as it comes (a full pipe would block the process).
final class PipeReader: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    private let group = DispatchGroup()
    init(_ h: FileHandle) {
        group.enter()
        DispatchQueue.global().async { [self] in
            let d = h.readDataToEndOfFile()
            lock.withLock { data = d }
            group.leave()
        }
    }
    func text() -> String {
        _ = group.wait(timeout: .now() + 2)
        return lock.withLock { String(decoding: data, as: UTF8.self) }
    }
}

/// Installs, updates or removes a team's kit on this Mac, according to the member's choice. Each part is
/// independent: an error on one does not prevent the others, and the state only keeps what succeeded.
public struct KitInstaller: Sendable {
    public let team: String
    public let teamName: String
    /// The team's kit folder on this Mac (local marketplace, state).
    public let dir: URL
    public let tools: KitTools

    public init(team: String, teamName: String, dir: URL, tools: KitTools) {
        self.team = team; self.teamName = teamName; self.dir = dir; self.tools = tools
    }

    /// Name of the local marketplace (lowercase letters, digits, dashes).
    public var marketplace: String { "agco-" + team.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined() }
    public var marketplaceDir: URL { dir.appendingPathComponent("marketplace", isDirectory: true) }
    /// What this Mac installed from the kit. Earlier versions named it `etat.json`.
    public var stateURL: URL { dir.appendingPathComponent("state.json") }

    /// Last kit published in the space, kept to display it and flag a new version. Earlier versions named it `publie.json`.
    public static func publishedURL(in dir: URL) -> URL {
        LegacyFile.adopt(dir.appendingPathComponent("publie.json"), as: dir.appendingPathComponent("published.json"))
    }

    public func loadState() -> KitInstallState {
        LegacyFile.adopt(dir.appendingPathComponent("etat.json"), as: stateURL)
        return (try? JSONDecoder().decode(KitInstallState.self, from: Data(contentsOf: stateURL))) ?? KitInstallState()
    }

    public func saveState(_ s: KitInstallState) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        LegacyFile.adopt(dir.appendingPathComponent("etat.json"), as: stateURL)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(s).write(to: stateURL, options: .atomic)
    }

    static func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    /// Applies the choice to the given kit; `nil` or an empty choice removes everything the kit had placed.
    public func apply(_ bundle: KitBundle?, choice: KitChoice, now: Int64 = nowMs()) -> (KitInstallState, KitApplyReport) {
        var state = loadState()
        var report = KitApplyReport()
        let kit = bundle ?? KitBundle()
        let profiles = Array(Set(choice.profiles.map(Self.real))).sorted()
        func save() { do { try saveState(state) } catch { report.errors.append(L(format: "kit state not saved: %@", "\(error)")) } }

        applySettings(kit, choice: choice, profiles: profiles, state: &state, report: &report); save()
        applyClaudeMd(kit, choice: choice, profiles: profiles, state: &state, report: &report); save()
        applyPlugins(kit, choice: choice, profiles: profiles, state: &state, report: &report); save()
        applySkills(kit, choice: choice, state: &state, report: &report)

        let nothingLeft = state.settingsLayers.isEmpty && state.claudeMdFiles.isEmpty && state.plugins.isEmpty && state.skills.isEmpty
        if bundle == nil || nothingLeft {
            state.version = 0; state.digest = ""; state.choice = .none; state.installedAt = 0; state.conflicts = []
        } else {
            state.version = kit.version; state.digest = kit.digest; state.installedAt = now
            state.choice = KitChoice(settings: choice.settings && kit.settings != nil, claudeMd: choice.claudeMd && kit.claudeMd != nil,
                                     plugins: choice.plugins.filter { n in kit.plugins.contains { $0.name == n } }.sorted(),
                                     skills: choice.skills.filter(kit.skillNames.contains).sorted(), profiles: profiles)
            state.conflicts = report.conflicts
        }
        save()
        return (state, report)
    }

    // MARK: Shared settings

    func applySettings(_ kit: KitBundle, choice: KitChoice, profiles: [String], state: inout KitInstallState, report: inout KitApplyReport) {
        let layer = choice.settings ? kit.settings?.objectValue : nil
        let targets = layer == nil ? [] : Array(Set(profiles.map { Self.real(($0 as NSString).appendingPathComponent("settings.json")) })).sorted()
        for file in Set(state.settingsLayers.keys).union(targets).sorted() {
            let url = URL(fileURLWithPath: file)
            do {
                var o = try KitSettings.load(url)
                let before = o
                if let old = state.settingsLayers[file] { KitSettings.remove(old, from: &o) }
                var changes: [KitSettingsChange] = []
                if let layer, targets.contains(file) {
                    let r = KitSettings.merge(layer, into: &o)
                    changes = r.changes
                    report.conflicts += r.conflicts.map { L(format: "%@: %@", Self.label(file), $0) }
                }
                if o != before {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try KitSettings.save(o, to: url)
                }
                if changes.isEmpty { state.settingsLayers[file] = nil } else { state.settingsLayers[file] = changes }
                report.done.append(targets.contains(file) ? L(format: "shared settings in %@", Self.label(file)) : L(format: "shared settings removed from %@", Self.label(file)))
            } catch {
                report.errors.append(L(format: "settings of %@: %@", Self.label(file), Self.message(error)))
            }
        }
    }

    /// `~/.claude-2/settings.json` rather than the full path.
    static func label(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func message(_ e: Error) -> String { (e as? AgtError)?.message ?? "\(e)" }

    // MARK: CLAUDE.md commun

    func applyClaudeMd(_ kit: KitBundle, choice: KitChoice, profiles: [String], state: inout KitInstallState, report: inout KitApplyReport) {
        let text = choice.claudeMd ? kit.claudeMd : nil
        let targets = text == nil ? [] : Array(Set(profiles.map { Self.real(($0 as NSString).appendingPathComponent("CLAUDE.md")) })).sorted()
        let fm = FileManager.default
        for file in Set(state.claudeMdFiles).union(targets).sorted() {
            let url = URL(fileURLWithPath: file)
            let common = url.deletingLastPathComponent().appendingPathComponent(KitClaudeMd.fileName(team: team))
            do {
                let current = fm.fileExists(atPath: file) ? String(decoding: try Data(contentsOf: url), as: UTF8.self) : ""
                if let text, targets.contains(file) {
                    try Data(text.utf8).write(to: common, options: .atomic)
                    let next = KitClaudeMd.add(to: current, team: team, teamName: teamName)
                    if next != current { try Data(next.utf8).write(to: url, options: .atomic) }
                    if !state.claudeMdFiles.contains(file) { state.claudeMdFiles.append(file) }
                    report.done.append(L(format: "shared CLAUDE.md imported by %@", Self.label(file)))
                } else {
                    let next = KitClaudeMd.remove(from: current, team: team)
                    if next != current { try Data(next.utf8).write(to: url, options: .atomic) }
                    if fm.fileExists(atPath: common.path) { try fm.removeItem(at: common) }
                    state.claudeMdFiles.removeAll { $0 == file }
                    report.done.append(L(format: "shared CLAUDE.md removed from %@", Self.label(file)))
                }
            } catch {
                report.errors.append(L(format: "CLAUDE.md %@: %@", Self.label(file), Self.message(error)))
            }
        }
        state.claudeMdFiles.sort()
    }

    // MARK: Plugins

    func claude(_ profile: String, _ args: [String], timeout: TimeInterval = 120) -> (ok: Bool, out: String) {
        guard let exe = tools.claude else { return (false, L("claude command not found")) }
        let (st, out) = tools.run(exe, args + ["--json"], ProfileLaunch.environment(configDir: profile), timeout)
        // One JSON line per result; "outcome" says whether the operation succeeded.
        let last = out.split(separator: "\n").last { $0.hasPrefix("{") }.map(String.init) ?? ""
        let outcome = (try? JSONDecoder().decode(JSONValue.self, from: Data(last.utf8)))?["outcome"]?.stringValue
        let message = (try? JSONDecoder().decode(JSONValue.self, from: Data(last.utf8)))?["message"]?.stringValue ?? out
        return (st == 0 && (outcome == nil || outcome == "ok"), message.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func applyPlugins(_ kit: KitBundle, choice: KitChoice, profiles: [String], state: inout KitInstallState, report: inout KitApplyReport) {
        let wanted = kit.plugins.filter { choice.plugins.contains($0.name) }
        let targets = wanted.isEmpty ? [] : profiles
        if !wanted.isEmpty {
            do { try KitFolder.writeMarketplace(kit, name: marketplace, teamName: teamName, to: marketplaceDir) } catch {
                report.errors.append(L(format: "local marketplace: %@", Self.message(error)))
                return
            }
        }
        for profile in Set(state.plugins.keys).union(targets).sorted() {
            let label = Self.label(profile)
            var installed = state.plugins[profile] ?? [:]
            let keep = targets.contains(profile) ? wanted : []
            if !keep.isEmpty {
                if state.plugins[profile] == nil {
                    let r = claude(profile, ["plugin", "marketplace", "add", marketplaceDir.path])
                    if !r.ok, !r.out.lowercased().contains("already") {
                        report.errors.append(L(format: "kit marketplace in %@: %@", label, r.out))
                        continue
                    }
                    if !r.ok { _ = claude(profile, ["plugin", "marketplace", "update", marketplace]) }
                    state.plugins[profile] = [:]
                } else {
                    let r = claude(profile, ["plugin", "marketplace", "update", marketplace])
                    if !r.ok { report.errors.append(L(format: "kit marketplace in %@: %@", label, r.out)); continue }
                }
            }
            for p in keep {
                let id = "\(p.name)@\(marketplace)"
                guard installed[p.name] != p.servedVersion else { continue }
                let r = installed[p.name] == nil ? claude(profile, ["plugin", "install", id]) : claude(profile, ["plugin", "update", id])
                if r.ok {
                    report.done.append(installed[p.name] == nil ? L(format: "plugin %@ installed in %@", p.name, label) : L(format: "plugin %@ updated in %@", p.name, label))
                    installed[p.name] = p.servedVersion
                    report.restartNeeded = true
                } else {
                    report.errors.append(L(format: "plugin %@ in %@: %@", p.name, label, r.out))
                }
            }
            for name in installed.keys.sorted() where !keep.contains(where: { $0.name == name }) {
                let r = claude(profile, ["plugin", "uninstall", "\(name)@\(marketplace)"])
                if r.ok || r.out.lowercased().contains("not installed") || r.out.lowercased().contains("not found") {
                    installed[name] = nil
                    report.done.append(L(format: "plugin %@ removed from %@", name, label))
                    report.restartNeeded = true
                } else {
                    report.errors.append(L(format: "removing plugin %@ from %@: %@", name, label, r.out))
                }
            }
            if keep.isEmpty, installed.isEmpty {
                let r = claude(profile, ["plugin", "marketplace", "remove", marketplace])
                if r.ok || r.out.lowercased().contains("not found") {
                    state.plugins[profile] = nil
                } else {
                    state.plugins[profile] = [:]
                    report.errors.append(L(format: "kit marketplace in %@: %@", label, r.out))
                }
            } else {
                state.plugins[profile] = installed
            }
        }
        if state.plugins.isEmpty, FileManager.default.fileExists(atPath: marketplaceDir.path) {
            try? FileManager.default.removeItem(at: marketplaceDir)
        }
    }

    // MARK: Skills

    /// Owner of a skill already present in `~/.claude/skills`: the `npx skills` source that placed it, or nil
    /// if it comes from elsewhere (link to a repository, manual copy, another tool).
    func skillOwner(_ name: String) -> (present: Bool, source: String?) {
        let path = tools.home.appendingPathComponent(".claude/skills/\(name)").path
        let present = (try? FileManager.default.attributesOfItem(atPath: path)) != nil
        let lockURL = tools.home.appendingPathComponent(".agents/.skill-lock.json")
        let lock = (try? JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: lockURL)))?["skills"]?[name]
        return (present, lock?["source"]?.stringValue ?? lock?["sourceUrl"]?.stringValue)
    }

    /// `https://gitlab.com/a/b.git`, `gitlab.com/a/b` and `a/b` (GitHub) designate the same repository.
    static func sameRepo(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            var t = s.lowercased()
            if let i = t.firstIndex(of: "#") { t = String(t[..<i]) }
            for p in ["https://", "http://", "git@", "github.com/", "github.com:", "www."] where t.hasPrefix(p) { t = String(t.dropFirst(p.count)) }
            if t.hasSuffix(".git") { t = String(t.dropLast(4)) }
            if t.hasSuffix("/") { t = String(t.dropLast()) }
            return t.replacingOccurrences(of: "gitlab.com:", with: "gitlab.com/")
        }
        return norm(a) == norm(b)
    }

    func npxSkills(_ args: [String]) -> (ok: Bool, out: String) {
        guard let exe = tools.npx else { return (false, L("npx command not found (Node.js)")) }
        let (st, out) = tools.run(exe, ["-y", "skills"] + args, ["HOME": tools.home.path, "DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1"], 300)
        return (st == 0, String(out.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400)))
    }

    func applySkills(_ kit: KitBundle, choice: KitChoice, state: inout KitInstallState, report: inout KitApplyReport) {
        // Removals first: skills unchecked or dropped from the kit.
        let wanted = Set(choice.skills).intersection(kit.skillNames)
        let gone = state.skills.keys.filter { !wanted.contains($0) }.sorted()
        if !gone.isEmpty {
            let r = npxSkills(["remove"] + gone + ["-g", "-y"])
            if r.ok {
                for n in gone { state.skills[n] = nil }
                report.done.append(L(format: "skills removed: %@", gone.joined(separator: ", ")))
            } else {
                report.errors.append(L(format: "removing skills %@: %@", gone.joined(separator: ", "), r.out))
            }
        }
        // New kit version: skills already placed from a branch (without a pinned version) are updated.
        if state.version != kit.version {
            let refresh = kit.skills.filter { $0.ref == nil }.flatMap { src in src.skills.filter { wanted.contains($0) && state.skills[$0] == src.source } }
            if !refresh.isEmpty {
                let r = npxSkills(["update"] + refresh + ["-g", "-y"])
                if r.ok { report.done.append(L(format: "skills updated: %@", refresh.joined(separator: ", "))) } else {
                    report.errors.append(L(format: "updating skills %@: %@", refresh.joined(separator: ", "), r.out))
                }
            }
        }
        for src in kit.skills {
            let names = src.skills.filter(wanted.contains).filter { state.skills[$0] != src.source }
            var ok: [String] = []
            for n in names {
                let owner = skillOwner(n)
                if owner.present, state.skills[n] == nil, !(owner.source.map { Self.sameRepo($0, src.repo) } ?? false) {
                    report.errors.append(L(format: "skill %@ already in ~/.claude/skills, installed by something else: one owner per skill, it is not replaced", n))
                } else {
                    ok.append(n)
                }
            }
            guard !ok.isEmpty else { continue }
            let r = npxSkills(["add", src.source, "-s"] + ok + ["-g", "-a", "claude-code", "-y"])
            if r.ok {
                for n in ok { state.skills[n] = src.source }
                report.done.append(L(format: "skills %@ installed from %@", ok.joined(separator: ", "), src.source))
            } else {
                report.errors.append(L(format: "skills from %@: %@", src.source, r.out))
            }
        }
    }
}
