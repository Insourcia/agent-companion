import AgtCore
import AgtTools
import ArgumentParser
import Foundation

/// `agco bus switch`: switches this Mac from the old bus (`agent-bus-*` scripts) to the team space, so that only
/// one logic delivers messages into sessions (gap 109). Preview by default, `--write` to apply,
/// `--revert` to put everything back as before from the state file.
struct BusSwitchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "switch",
        abstract: L("Moves this Mac from the old bus (agent-bus-* scripts) to the team space; --revert puts everything back as before."),
        discussion: L("""
        Without options: preview, nothing is changed. With --write:
          · removes the agent-bus-* hooks from the tracked profiles (kept in the state file, copy settings.json.agt-bak);
          · stops the com.agent-bus.* launchd services and sets their plist aside (<plist>.agco-off);
          · sets ~/.agent-bus/disabled, read by the scripts that know to honor it;
          · turns off the app's reading of the old bus.
        Refused as long as no team (space or peer to peer) is connected: this Mac must not end up cut off from the team.
        """), aliases: ["basculer"])
    @Flag(name: .long, help: ArgumentHelp(L("Apply (after confirmation, unless --yes)."))) var write = false
    @Flag(name: .long, help: ArgumentHelp(L("No confirmation (with --write or --revert)."))) var yes = false
    @Flag(name: [.customLong("revert"), .customLong("retour")], help: ArgumentHelp(L("Go back to the old bus, from the state file."))) var revert = false

    static var stateURL: URL { AgtPaths().supportDir.appendingPathComponent("bascule-ancien-bus.json") }
    static var agentsDir: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents") }
    static var markerURL: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".agent-bus/disabled") }

    func run() throws {
        if revert { try back(); return }
        if let s = try? Self.loadState() {
            print(L(format: "this Mac already switched on %@: agco bus switch --revert to go back to the old bus", formatAgo(s.at)))
            return
        }
        let profiles = (daemonCall("hooks.status").arrayValue ?? []).compactMap { $0["config_dir"]?.stringValue }
        let buses = daemonCall("bus.status")["buses"]?.arrayValue ?? []
        // A team bus is a space team or a peer-to-peer team: either one carries the team once the old bus is off.
        func isTeam(_ b: JSONValue) -> Bool {
            (b["space"] != nil && b["space"] != .null) || (b["peer"] != nil && b["peer"] != .null)
        }
        let space = buses.filter { isTeam($0) && $0["enabled"]?.boolValue == true && $0["status"]?.stringValue == "connecte" }
        let legacyBuses = buses.filter { !isTeam($0) && $0["local"]?.boolValue != true && $0["enabled"]?.boolValue == true }
            .compactMap { $0["bus"]?.stringValue }
        let plists = LegacyBusSwitch.launchAgentPlists(in: Self.agentsDir)
        let fingerprints = Dictionary(uniqueKeysWithValues: profiles.map { ($0, HookEditor.fingerprint(configDir: $0)) })

        print(space.isEmpty ? L("Connected team: none")
              : L(format: "Connected team: %@", space.compactMap { $0["label"]?.stringValue }.joined(separator: ", ")))
        var nothing = true
        for dir in profiles {
            let hooks = LegacyBusSwitch.legacyHooks(configDir: dir)
            guard !hooks.isEmpty else { continue }
            nothing = false
            print(L(format: "%@/settings.json: hooks to remove", dir))
            for h in hooks { print("  " + L(format: "%@: %@", "\(h.event)\(h.matcher.map { " [\($0)]" } ?? "")", h.command)) }
        }
        for p in plists { nothing = false; print(L(format: "launchd service to stop and set aside: %@", p.lastPathComponent)) }
        for b in legacyBuses { nothing = false; print(L(format: "app reading to turn off: bus %@", b)) }
        if !FileManager.default.fileExists(atPath: Self.markerURL.path) { print(L("marker to set: ~/.agent-bus/disabled")) }
        if nothing { print(L("nothing from the old bus runs on this Mac")) }
        guard !space.isEmpty else {
            fail(L("switch refused: no team connected (space or peer to peer), this Mac would be cut off from the team"), code: Exit.error)
        }
        guard write else { print("\n" + L("Nothing was changed. To apply: agco bus switch --write")); return }
        if !yes {
            guard isatty(0) != 0 else { fail(L("confirmation required: --yes outside a terminal"), code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write(Data(L("Switch this Mac to the team space? (y/N) ").utf8))
            guard let a = readLine()?.lowercased(), ["o", "oui", "y", "yes"].contains(a) else { print(L("nothing was changed")); return }
        }

        // The state is written even if a step fails: `--revert` undoes what was done. `fail` terminates the
        // process without going through a `defer`, hence the explicit write before each exit.
        var state = LegacyBusSwitch.State(at: Int64(Date().timeIntervalSince1970 * 1000))
        func stop(_ what: String) -> Never {
            try? Self.save(state)
            fail(L(format: "%@. The steps so far are recorded: agco bus switch --revert", what), code: Exit.error)
        }
        for dir in profiles {
            do {
                let removed = try LegacyBusSwitch.stripProfile(configDir: dir, expected: fingerprints[dir] ?? nil)
                if !removed.isEmpty { state.profiles.append(.init(configDir: dir, hooks: removed)) }
            } catch { stop(L(format: "%@: %@", "\(dir)/settings.json", "\(error)")) }
        }
        for p in plists {
            let label = (p.lastPathComponent as NSString).deletingPathExtension
            _ = Self.launchctl(["bootout", "gui/\(getuid())", p.path])
            let parked = p.path + LegacyBusSwitch.parkedSuffix
            do { try FileManager.default.moveItem(atPath: p.path, toPath: parked) }
            catch { stop(L(format: "%@: %@", p.lastPathComponent, "\(error)")) }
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
        do { try Self.save(state) } catch { fail(L(format: "state file %@: %@", Self.stateURL.path, "\(error)"), code: Exit.error) }
        print(L("this Mac now goes through the team space. Sessions already open reread their hooks on their own. To go back: agco bus switch --revert"))
    }

    func back() throws {
        guard let s = try? Self.loadState() else { fail(L("this Mac was not switched: nothing to put back"), code: Exit.notFound) }
        print(L(format: "Back to the old bus (switched on %@):", formatAgo(s.at)))
        for p in s.profiles { print("  " + L(format: "%@/settings.json: %lld hook(s) put back", p.configDir, p.hooks.count)) }
        for a in s.launchAgents { print("  " + L(format: "launchd service restarted: %@", a.label)) }
        for b in s.buses { print("  " + L(format: "app reading turned back on: bus %@", b)) }
        if s.marker != nil { print("  " + L("marker removed: ~/.agent-bus/disabled")) }
        if !yes {
            guard isatty(0) != 0 else { fail(L("confirmation required: --yes outside a terminal"), code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write(Data(L("Go back to the old bus? (y/N) ").utf8))
            guard let a = readLine()?.lowercased(), ["o", "oui", "y", "yes"].contains(a) else { print(L("nothing was changed")); return }
        }
        for p in s.profiles {
            do { try LegacyBusSwitch.restoreProfile(p) } catch { fail(L(format: "%@: %@", "\(p.configDir)/settings.json", "\(error)"), code: Exit.error) }
        }
        for a in s.launchAgents where FileManager.default.fileExists(atPath: a.parked) {
            do { try FileManager.default.moveItem(atPath: a.parked, toPath: a.plist) } catch { fail(L(format: "%@: %@", a.label, "\(error)"), code: Exit.error) }
            let (code, out) = Self.launchctl(["bootstrap", "gui/\(getuid())", a.plist])
            if code != 0 { print("  " + L(format: "%@: launchctl bootstrap returned %lld %@", a.label, Int64(code), out)) }
        }
        if let m = s.marker { try? FileManager.default.removeItem(atPath: m) }
        for b in s.buses { _ = daemonCall("bus.enable", ["bus": .string(b), "enabled": .bool(true)]) }
        // The state file is kept alongside, dated, rather than deleted.
        let done = Self.stateURL.deletingPathExtension().appendingPathExtension("retour-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: Self.stateURL, to: done)
        print(L("old bus restored on this Mac"))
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
        guard (try? p.run()) != nil else { return (-1, L("launchctl not found")) }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
