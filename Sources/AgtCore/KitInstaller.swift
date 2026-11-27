import Foundation

/// Ce qu'un membre choisit d'installer du kit de son équipe. Rien n'est installé sans qu'il l'ait coché.
public struct KitChoice: Codable, Equatable, Sendable {
    public var settings: Bool
    public var claudeMd: Bool
    public var plugins: [String]
    public var skills: [String]
    /// Dossiers de configuration Claude Code (`~/.claude`, `~/.claude-2`…) où installer.
    public var profiles: [String]

    public init(settings: Bool = false, claudeMd: Bool = false, plugins: [String] = [], skills: [String] = [], profiles: [String] = []) {
        self.settings = settings; self.claudeMd = claudeMd; self.plugins = plugins; self.skills = skills; self.profiles = profiles
    }

    public static let none = KitChoice()
    public var isEmpty: Bool { !settings && !claudeMd && plugins.isEmpty && skills.isEmpty }
}

/// Ce que le kit a posé sur ce Mac, pour le mettre à jour ou le retirer sans toucher au reste.
public struct KitInstallState: Codable, Equatable, Sendable {
    public var version = 0
    public var digest = ""
    public var choice = KitChoice.none
    public var installedAt: Int64 = 0
    /// settings.json (chemin réel) → ce que la couche commune y a ajouté.
    public var settingsLayers: [String: [KitSettingsChange]] = [:]
    /// CLAUDE.md (chemin réel) qui importent le CLAUDE.md commun.
    public var claudeMdFiles: [String] = []
    /// Dossier de configuration (chemin réel) → plugin → version servie installée.
    public var plugins: [String: [String: String]] = [:]
    /// Skill → source `npx skills` installée.
    public var skills: [String: String] = [:]
    /// Réglages du profil gardés parce qu'ils différaient de la couche commune (`profil : clé`).
    public var conflicts: [String] = []
    /// Dernière version publiée signalée par une notification.
    public var notifiedVersion: Int?

    public init() {}
    public var isInstalled: Bool { version > 0 }
}

/// Bilan d'une installation : ce qui a été fait, ce qui a échoué (le reste a continué).
public struct KitApplyReport: Codable, Equatable, Sendable {
    public var done: [String] = []
    public var errors: [String] = []
    public var conflicts: [String] = []
    public var restartNeeded = false
}

/// Commandes externes : `claude plugin …` et `npx skills …`. Remplaçables dans les essais.
public struct KitTools: Sendable {
    public var claude: String?
    public var npx: String?
    public var home: URL
    public var run: @Sendable (_ exe: String, _ args: [String], _ env: [String: String], _ timeout: TimeInterval) -> (Int32, String)

    public init(claude: String?, npx: String?, home: URL,
                run: @escaping @Sendable (String, [String], [String: String], TimeInterval) -> (Int32, String) = KitTools.runProcess) {
        self.claude = claude; self.npx = npx; self.home = home; self.run = run
    }

    /// Binaires trouvés aux emplacements habituels (le démon n'a pas le PATH d'un terminal).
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
        do { try p.run() } catch { return (-1, "\(exe) introuvable ou non exécutable : \(error)") }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); p.waitUntilExit(); return (-2, "délai dépassé (\(Int(timeout)) s) : \(reader.text())") }
        p.waitUntilExit()
        return (p.terminationStatus, reader.text())
    }
}

/// Lit la sortie d'un processus au fil de l'eau (un tube plein bloquerait le processus).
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

/// Installe, met à jour ou retire le kit d'une équipe sur ce Mac, selon le choix du membre. Chaque partie est
/// indépendante : une erreur sur l'une n'empêche pas les autres, et l'état ne garde que ce qui a réussi.
public struct KitInstaller: Sendable {
    public let team: String
    public let teamName: String
    /// Dossier du kit de l'équipe sur ce Mac (marketplace locale, état).
    public let dir: URL
    public let tools: KitTools

    public init(team: String, teamName: String, dir: URL, tools: KitTools) {
        self.team = team; self.teamName = teamName; self.dir = dir; self.tools = tools
    }

    /// Nom de la marketplace locale (minuscules, chiffres, tirets).
    public var marketplace: String { "agco-" + team.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined() }
    public var marketplaceDir: URL { dir.appendingPathComponent("marketplace", isDirectory: true) }
    public var stateURL: URL { dir.appendingPathComponent("etat.json") }

    public func loadState() -> KitInstallState {
        (try? JSONDecoder().decode(KitInstallState.self, from: Data(contentsOf: stateURL))) ?? KitInstallState()
    }

    public func saveState(_ s: KitInstallState) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(s).write(to: stateURL, options: .atomic)
    }

    static func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    /// Applique le choix au kit donné ; `nil` ou un choix vide retire tout ce que le kit avait posé.
    public func apply(_ bundle: KitBundle?, choice: KitChoice, now: Int64 = nowMs()) -> (KitInstallState, KitApplyReport) {
        var state = loadState()
        var report = KitApplyReport()
        let kit = bundle ?? KitBundle()
        let profiles = Array(Set(choice.profiles.map(Self.real))).sorted()
        func save() { do { try saveState(state) } catch { report.errors.append("état du kit non enregistré : \(error)") } }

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

    // MARK: Réglages communs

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
                    report.conflicts += r.conflicts.map { "\(Self.label(file)) : \($0)" }
                }
                if o != before {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try KitSettings.save(o, to: url)
                }
                if changes.isEmpty { state.settingsLayers[file] = nil } else { state.settingsLayers[file] = changes }
                report.done.append(targets.contains(file) ? "réglages communs dans \(Self.label(file))" : "réglages communs retirés de \(Self.label(file))")
            } catch {
                report.errors.append("réglages de \(Self.label(file)) : \(Self.message(error))")
            }
        }
    }

    /// `~/.claude-2/settings.json` plutôt que le chemin entier.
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
                    report.done.append("CLAUDE.md commun importé par \(Self.label(file))")
                } else {
                    let next = KitClaudeMd.remove(from: current, team: team)
                    if next != current { try Data(next.utf8).write(to: url, options: .atomic) }
                    if fm.fileExists(atPath: common.path) { try fm.removeItem(at: common) }
                    state.claudeMdFiles.removeAll { $0 == file }
                    report.done.append("CLAUDE.md commun retiré de \(Self.label(file))")
                }
            } catch {
                report.errors.append("CLAUDE.md \(Self.label(file)) : \(Self.message(error))")
            }
        }
        state.claudeMdFiles.sort()
    }

    // MARK: Plugins

    func claude(_ profile: String, _ args: [String], timeout: TimeInterval = 120) -> (ok: Bool, out: String) {
        guard let exe = tools.claude else { return (false, "commande claude introuvable") }
        let (st, out) = tools.run(exe, args + ["--json"], ["CLAUDE_CONFIG_DIR": profile], timeout)
        // Une ligne JSON par résultat ; « outcome » dit si l'opération a réussi.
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
                report.errors.append("marketplace locale : \(Self.message(error))")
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
                        report.errors.append("marketplace du kit dans \(label) : \(r.out)")
                        continue
                    }
                    if !r.ok { _ = claude(profile, ["plugin", "marketplace", "update", marketplace]) }
                    state.plugins[profile] = [:]
                } else {
                    let r = claude(profile, ["plugin", "marketplace", "update", marketplace])
                    if !r.ok { report.errors.append("marketplace du kit dans \(label) : \(r.out)"); continue }
                }
            }
            for p in keep {
                let id = "\(p.name)@\(marketplace)"
                guard installed[p.name] != p.servedVersion else { continue }
                let r = installed[p.name] == nil ? claude(profile, ["plugin", "install", id]) : claude(profile, ["plugin", "update", id])
                if r.ok {
                    report.done.append("plugin \(p.name) \(installed[p.name] == nil ? "installé" : "mis à jour") dans \(label)")
                    installed[p.name] = p.servedVersion
                    report.restartNeeded = true
                } else {
                    report.errors.append("plugin \(p.name) dans \(label) : \(r.out)")
                }
            }
            for name in installed.keys.sorted() where !keep.contains(where: { $0.name == name }) {
                let r = claude(profile, ["plugin", "uninstall", "\(name)@\(marketplace)"])
                if r.ok || r.out.lowercased().contains("not installed") || r.out.lowercased().contains("not found") {
                    installed[name] = nil
                    report.done.append("plugin \(name) retiré de \(label)")
                    report.restartNeeded = true
                } else {
                    report.errors.append("retrait du plugin \(name) de \(label) : \(r.out)")
                }
            }
            if keep.isEmpty, installed.isEmpty {
                let r = claude(profile, ["plugin", "marketplace", "remove", marketplace])
                if r.ok || r.out.lowercased().contains("not found") {
                    state.plugins[profile] = nil
                } else {
                    state.plugins[profile] = [:]
                    report.errors.append("marketplace du kit dans \(label) : \(r.out)")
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

    /// Propriétaire d'un skill déjà présent dans `~/.claude/skills` : la source `npx skills` qui l'a posé, ou nil
    /// s'il vient d'ailleurs (lien vers un dépôt, copie à la main, autre outil).
    func skillOwner(_ name: String) -> (present: Bool, source: String?) {
        let path = tools.home.appendingPathComponent(".claude/skills/\(name)").path
        let present = (try? FileManager.default.attributesOfItem(atPath: path)) != nil
        let lockURL = tools.home.appendingPathComponent(".agents/.skill-lock.json")
        let lock = (try? JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: lockURL)))?["skills"]?[name]
        return (present, lock?["source"]?.stringValue ?? lock?["sourceUrl"]?.stringValue)
    }

    /// `https://gitlab.com/a/b.git`, `gitlab.com/a/b` et `a/b` (GitHub) désignent le même dépôt.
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
        guard let exe = tools.npx else { return (false, "commande npx introuvable (Node.js)") }
        let (st, out) = tools.run(exe, ["-y", "skills"] + args, ["HOME": tools.home.path, "DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1"], 300)
        return (st == 0, String(out.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400)))
    }

    func applySkills(_ kit: KitBundle, choice: KitChoice, state: inout KitInstallState, report: inout KitApplyReport) {
        // Retraits d'abord : skills décochés ou sortis du kit.
        let wanted = Set(choice.skills).intersection(kit.skillNames)
        let gone = state.skills.keys.filter { !wanted.contains($0) }.sorted()
        if !gone.isEmpty {
            let r = npxSkills(["remove"] + gone + ["-g", "-y"])
            if r.ok {
                for n in gone { state.skills[n] = nil }
                report.done.append("skills retirés : \(gone.joined(separator: ", "))")
            } else {
                report.errors.append("retrait des skills \(gone.joined(separator: ", ")) : \(r.out)")
            }
        }
        // Nouvelle version du kit : les skills déjà posés depuis une branche (sans version épinglée) sont mis à jour.
        if state.version != kit.version {
            let refresh = kit.skills.filter { $0.ref == nil }.flatMap { src in src.skills.filter { wanted.contains($0) && state.skills[$0] == src.source } }
            if !refresh.isEmpty {
                let r = npxSkills(["update"] + refresh + ["-g", "-y"])
                if r.ok { report.done.append("skills mis à jour : \(refresh.joined(separator: ", "))") } else {
                    report.errors.append("mise à jour des skills \(refresh.joined(separator: ", ")) : \(r.out)")
                }
            }
        }
        for src in kit.skills {
            let names = src.skills.filter(wanted.contains).filter { state.skills[$0] != src.source }
            var ok: [String] = []
            for n in names {
                let owner = skillOwner(n)
                if owner.present, state.skills[n] == nil, !(owner.source.map { Self.sameRepo($0, src.depot) } ?? false) {
                    report.errors.append("skill \(n) déjà présent dans ~/.claude/skills, installé par autre chose : un seul propriétaire par skill, il n'est pas remplacé")
                } else {
                    ok.append(n)
                }
            }
            guard !ok.isEmpty else { continue }
            let r = npxSkills(["add", src.source, "-s"] + ok + ["-g", "-a", "claude-code", "-y"])
            if r.ok {
                for n in ok { state.skills[n] = src.source }
                report.done.append("skills \(ok.joined(separator: ", ")) installés depuis \(src.source)")
            } else {
                report.errors.append("skills de \(src.source) : \(r.out)")
            }
        }
    }
}
