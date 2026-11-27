import AgtCore
import AgtTools
import ArgumentParser
import Foundation

/// `agco bus basculer` : fait passer ce Mac de l'ancien bus (scripts `agent-bus-*`) à l'espace d'équipe, pour qu'une
/// seule logique remette les messages dans les sessions (écart 109). Aperçu par défaut, `--write` pour appliquer,
/// `--retour` pour tout remettre comme avant depuis le fichier d'état.
struct BusSwitchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "basculer",
        abstract: "Passe ce Mac de l'ancien bus (scripts agent-bus-*) à l'espace d'équipe ; --retour remet tout comme avant.",
        discussion: """
        Sans option : aperçu, rien n'est modifié. Avec --write :
          · retire les hooks agent-bus-* des profils suivis (gardés dans le fichier d'état, copie settings.json.agt-bak) ;
          · arrête les services launchd com.agent-bus.* et met leur plist de côté (<plist>.agco-off) ;
          · pose ~/.agent-bus/disabled, lu par les scripts qui savent le respecter ;
          · coupe la lecture de l'ancien bus par l'app.
        Refusé tant qu'aucune équipe de l'espace n'est connectée : ce Mac ne doit pas se retrouver coupé de l'équipe.
        """)
    @Flag(name: .long, help: "Appliquer (après confirmation, sauf --yes).") var write = false
    @Flag(name: .long, help: "Sans confirmation (avec --write ou --retour).") var yes = false
    @Flag(name: .long, help: "Revenir à l'ancien bus, depuis le fichier d'état.") var retour = false

    static var stateURL: URL { AgtPaths().supportDir.appendingPathComponent("bascule-ancien-bus.json") }
    static var agentsDir: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents") }
    static var markerURL: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".agent-bus/disabled") }

    func run() throws {
        if retour { try back(); return }
        if let s = try? Self.loadState() {
            print("ce Mac est déjà basculé depuis le \(formatAgo(s.at)) : agco bus basculer --retour pour revenir à l'ancien bus")
            return
        }
        let profiles = (daemonCall("hooks.status").arrayValue ?? []).compactMap { $0["config_dir"]?.stringValue }
        let buses = daemonCall("bus.status")["buses"]?.arrayValue ?? []
        let espace = buses.filter { $0["espace"] != nil && $0["espace"] != .null && $0["enabled"]?.boolValue == true && $0["status"]?.stringValue == "connecte" }
        let legacyBuses = buses.filter { ($0["espace"] == nil || $0["espace"] == .null) && $0["local"]?.boolValue != true && $0["enabled"]?.boolValue == true }
            .compactMap { $0["bus"]?.stringValue }
        let plists = LegacyBusSwitch.launchAgentPlists(in: Self.agentsDir)
        let fingerprints = Dictionary(uniqueKeysWithValues: profiles.map { ($0, HookEditor.fingerprint(configDir: $0)) })

        print("Équipe de l'espace connectée : " + (espace.isEmpty ? "aucune" : espace.compactMap { $0["label"]?.stringValue }.joined(separator: ", ")))
        var nothing = true
        for dir in profiles {
            let hooks = LegacyBusSwitch.legacyHooks(configDir: dir)
            guard !hooks.isEmpty else { continue }
            nothing = false
            print("\(dir)/settings.json : hooks à retirer")
            for h in hooks { print("  \(h.event)\(h.matcher.map { " [\($0)]" } ?? "") : \(h.command)") }
        }
        for p in plists { nothing = false; print("service launchd à arrêter et mettre de côté : \(p.lastPathComponent)") }
        for b in legacyBuses { nothing = false; print("lecture par l'app à couper : bus \(b)") }
        if !FileManager.default.fileExists(atPath: Self.markerURL.path) { print("marqueur à poser : ~/.agent-bus/disabled") }
        if nothing { print("rien de l'ancien bus ne tourne sur ce Mac") }
        guard !espace.isEmpty else {
            fail("bascule refusée : aucune équipe de l'espace connectée, ce Mac serait coupé de l'équipe", code: Exit.error)
        }
        guard write else { print("\nRien n'a été modifié. Pour appliquer : agco bus basculer --write"); return }
        if !yes {
            guard isatty(0) != 0 else { fail("confirmation requise : --yes hors d'un terminal", code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write(Data("Basculer ce Mac sur l'espace d'équipe ? (o/N) ".utf8))
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" else { print("rien n'a été modifié"); return }
        }

        // L'état est écrit même si une étape échoue : `--retour` défait ce qui a été fait. `fail` termine le
        // processus sans passer par un `defer`, d'où l'écriture explicite avant chaque sortie.
        var state = LegacyBusSwitch.State(at: Int64(Date().timeIntervalSince1970 * 1000))
        func stop(_ what: String) -> Never {
            try? Self.save(state)
            fail("\(what). Ce qui précède est noté : agco bus basculer --retour", code: Exit.error)
        }
        for dir in profiles {
            do {
                let removed = try LegacyBusSwitch.stripProfile(configDir: dir, expected: fingerprints[dir] ?? nil)
                if !removed.isEmpty { state.profiles.append(.init(configDir: dir, hooks: removed)) }
            } catch { stop("\(dir)/settings.json : \(error)") }
        }
        for p in plists {
            let label = (p.lastPathComponent as NSString).deletingPathExtension
            _ = Self.launchctl(["bootout", "gui/\(getuid())", p.path])
            let parked = p.path + LegacyBusSwitch.parkedSuffix
            do { try FileManager.default.moveItem(atPath: p.path, toPath: parked) }
            catch { stop("\(p.lastPathComponent) : \(error)") }
            state.launchAgents.append(.init(label: label, plist: p.path, parked: parked))
        }
        if !FileManager.default.fileExists(atPath: Self.markerURL.path) {
            try? FileManager.default.createDirectory(at: Self.markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? LegacyBusSwitch.markerText.write(to: Self.markerURL, atomically: true, encoding: .utf8)) != nil { state.marker = Self.markerURL.path }
        }
        for b in legacyBuses {
            _ = daemonCall("bus.enable", ["bus": .string(b), "enabled": .bool(false)])
            state.buses.append(b)
        }
        do { try Self.save(state) } catch { fail("fichier d'état \(Self.stateURL.path) : \(error)", code: Exit.error) }
        print("ce Mac passe par l'espace d'équipe. Les sessions déjà ouvertes relisent leurs hooks d'elles-mêmes. Retour : agco bus basculer --retour")
    }

    func back() throws {
        guard let s = try? Self.loadState() else { fail("ce Mac n'a pas été basculé : rien à remettre", code: Exit.notFound) }
        print("Retour à l'ancien bus (bascule du \(formatAgo(s.at))) :")
        for p in s.profiles { print("  \(p.configDir)/settings.json : \(p.hooks.count) hook(s) remis") }
        for a in s.launchAgents { print("  service launchd relancé : \(a.label)") }
        for b in s.buses { print("  lecture par l'app rouverte : bus \(b)") }
        if s.marker != nil { print("  marqueur retiré : ~/.agent-bus/disabled") }
        if !yes {
            guard isatty(0) != 0 else { fail("confirmation requise : --yes hors d'un terminal", code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write(Data("Revenir à l'ancien bus ? (o/N) ".utf8))
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" else { print("rien n'a été modifié"); return }
        }
        for p in s.profiles {
            do { try LegacyBusSwitch.restoreProfile(p) } catch { fail("\(p.configDir)/settings.json : \(error)", code: Exit.error) }
        }
        for a in s.launchAgents where FileManager.default.fileExists(atPath: a.parked) {
            do { try FileManager.default.moveItem(atPath: a.parked, toPath: a.plist) } catch { fail("\(a.label) : \(error)", code: Exit.error) }
            let (code, out) = Self.launchctl(["bootstrap", "gui/\(getuid())", a.plist])
            if code != 0 { print("  \(a.label) : launchctl bootstrap a rendu \(code) \(out)") }
        }
        if let m = s.marker { try? FileManager.default.removeItem(atPath: m) }
        for b in s.buses { _ = daemonCall("bus.enable", ["bus": .string(b), "enabled": .bool(true)]) }
        // Le fichier d'état est gardé à côté, daté, plutôt qu'effacé.
        let done = Self.stateURL.deletingPathExtension().appendingPathExtension("retour-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: Self.stateURL, to: done)
        print("ancien bus rétabli sur ce Mac")
    }

    static func loadState() throws -> LegacyBusSwitch.State {
        try JSONDecoder().decode(LegacyBusSwitch.State.self, from: Data(contentsOf: stateURL))
    }

    static func save(_ s: LegacyBusSwitch.State) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try e.encode(s).write(to: stateURL, options: .atomic)
    }

    static func launchctl(_ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        guard (try? p.run()) != nil else { return (-1, "launchctl introuvable") }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
