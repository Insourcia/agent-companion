import AgtCore
import Foundation

/// Switches a stdio declaration to the `agco mcp-relay` relay, and back, in a `{"mcpServers": …}` file.
/// Only the entry's `command` and `args` change; the rest of the text (key order, indentation, other servers)
/// stays byte for byte, and the result is reread before being returned.
public enum MCPDeclarationFile {
    /// Servers whose declaration already goes through the relay.
    public static func relayed(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let servers = (o["mcpServers"] as? [String: Any]) ?? o
        return servers.compactMap { name, raw in
            guard let v = raw as? [String: Any], let c = v["command"] as? String,
                  MCPRelayDecl.unwrap(command: c, args: (v["args"] as? [String]) ?? []) != nil else { return nil }
            return name
        }.sorted()
    }

    /// `.claude.json` file of a Claude Code profile: in its folder when `CLAUDE_CONFIG_DIR` points to it,
    /// next to `~/.claude` otherwise (default profile).
    public static func profileFile(configDir: String) -> URL {
        let base = URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath)
        let inside = base.appendingPathComponent(".claude.json")
        return FileManager.default.fileExists(atPath: inside.path) ? inside : base.deletingLastPathComponent().appendingPathComponent(".claude.json")
    }

    /// Declarations of a profile's user scope (`mcpServers` at the root of `.claude.json`).
    public static func userServers(_ file: URL) -> [String: [String: Any]] {
        guard let data = try? Data(contentsOf: file), let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return (o["mcpServers"] as? [String: [String: Any]]) ?? [:]
    }

    /// Declaration relayed (`relay`) or restored to its original command; nil if it is already in that state
    /// or if it is not a stdio declaration.
    public static func relayEntry(_ entry: [String: Any], name: String, relay: Bool, agco: String) -> [String: Any]? {
        if let type = entry["type"] as? String, type != "stdio" { return nil }
        guard let command = entry["command"] as? String else { return nil }
        let args = (entry["args"] as? [String]) ?? []
        let current = MCPRelayDecl.unwrap(command: command, args: args)
        var out = entry
        if relay {
            guard current == nil else { return nil }
            out["command"] = agco
            out["args"] = MCPRelayDecl.wrap(name: name, command: command, args: args)
        } else {
            guard let current else { return nil }
            out["command"] = current.command
            out["args"] = current.args
        }
        return out
    }

    /// Is the declaration relayed, in an `mcpServers` dictionary?
    public static func isRelayed(_ entry: [String: Any]) -> Bool {
        guard let c = entry["command"] as? String else { return false }
        return MCPRelayDecl.unwrap(command: c, args: (entry["args"] as? [String]) ?? []) != nil
    }

    /// File text with entry `name` relayed (`relay`) or restored to its original command.
    /// Returns nil if nothing changes (already in the desired state).
    public static func setRelay(_ text: String, name: String, relay: Bool, agco: String) throws -> String? {
        let b = Array(text.utf8)
        guard let root = JSONText.skipWS(b, 0), root < b.count, b[root] == UInt8(ascii: "{"),
              let top = JSONText.members(b, object: root) else { throw MCPBridgeFailure(L("declarations file: JSON object expected")) }
        // `{"mcpServers": {...}}`, or directly `{name: declaration}`.
        var servers = top
        if let m = top.first(where: { $0.key == "mcpServers" }) {
            guard b[m.value.lowerBound] == UInt8(ascii: "{"), let inner = JSONText.members(b, object: m.value.lowerBound) else {
                throw MCPBridgeFailure(L("mcpServers: object expected"))
            }
            servers = inner
        }
        guard let entry = servers.first(where: { $0.key == name }) else { throw MCPBridgeFailure(L(format: "server %@ missing from the file", name)) }
        guard b[entry.value.lowerBound] == UInt8(ascii: "{"), let fields = JSONText.members(b, object: entry.value.lowerBound),
              let cmdField = fields.first(where: { $0.key == "command" }) else {
            throw MCPBridgeFailure(L(format: "“%@”: stdio declaration (command) expected", name))
        }
        let decoded = try JSONSerialization.jsonObject(with: Data(b[entry.value]), options: []) as? [String: Any] ?? [:]
        if let type = decoded["type"] as? String, type != "stdio" { throw MCPBridgeFailure(L(format: "“%@”: %@ server, not stdio", name, type)) }
        guard let command = decoded["command"] as? String else { throw MCPBridgeFailure(L(format: "“%@”: command expected", name)) }
        let args = (decoded["args"] as? [String]) ?? []
        let current = MCPRelayDecl.unwrap(command: command, args: args)

        let newCommand: String, newArgs: [String]
        if relay {
            guard current == nil else { return nil }
            newCommand = agco
            newArgs = MCPRelayDecl.wrap(name: name, command: command, args: args)
        } else {
            guard let current else { return nil }
            (newCommand, newArgs) = current
        }

        let argsField = fields.first { $0.key == "args" }
        var edits: [(Range<Int>, String)] = [(cmdField.value, try JSONText.encode(newCommand))]
        if let argsField {
            edits.append((argsField.value, JSONText.array(newArgs, like: b, at: argsField)))
        } else {
            // No `args`: added right after `command`, at the same indentation.
            let indent = JSONText.indent(b, before: cmdField.keyRange.lowerBound)
            let sep = indent.map { ",\n\($0)" } ?? ", "
            let insert = "\(sep)\"args\": " + JSONText.array(newArgs, like: b, at: cmdField)
            edits.append((cmdField.value.upperBound..<cmdField.value.upperBound, insert))
        }
        var out = b
        for (r, s) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) { out.replaceSubrange(r, with: Array(s.utf8)) }
        let result = String(decoding: out, as: UTF8.self)

        // Reread: the entry does have the new command, and everything else is identical.
        guard let before = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary,
              let after = try JSONSerialization.jsonObject(with: Data(out)) as? NSDictionary else {
            throw MCPBridgeFailure(L("cannot reread the modified file"))
        }
        let expected = NSMutableDictionary(dictionary: before)
        let path: [String] = top.contains { $0.key == "mcpServers" } ? ["mcpServers", name] : [name]
        let entryDict = (decoded as NSDictionary).mutableCopy() as! NSMutableDictionary
        entryDict["command"] = newCommand
        entryDict["args"] = newArgs
        if path.count == 2 {
            let s = NSMutableDictionary(dictionary: expected["mcpServers"] as! NSDictionary)
            s[name] = entryDict
            expected["mcpServers"] = s
        } else {
            expected[name] = entryDict
        }
        guard after.isEqual(to: expected as! [AnyHashable: Any]) else {
            throw MCPBridgeFailure(L("change refused: the file read back does not match what was expected"))
        }
        return result
    }

    /// Replaces the declaration of `name` in a profile's user scope, through `claude mcp` (never by editing
    /// `.claude.json`, which open sessions rewrite).
    public static func redeclare(_ name: String, entry: [String: Any], label: String, configDir: String, file: URL,
                                 binary: String? = ClaudeCLI.binary()) -> (ok: Bool, output: String) {
        let p = (label: label, configDir: configDir, file: file)
        guard let bin = binary else { return (false, L(format: "%@: claude binary not found", p.label)) }
        var env = ClaudeCLI.cleanEnvironment(configDir: p.configDir)
        // Default profile: `.claude.json` next to `~/.claude`, without CLAUDE_CONFIG_DIR.
        if p.file.deletingLastPathComponent().path != URL(fileURLWithPath: (p.configDir as NSString).expandingTildeInPath).path {
            env["CLAUDE_CONFIG_DIR"] = nil
        }
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return (false, L(format: "%@: unreadable declaration", p.label))
        }
        func run(_ args: [String]) -> (Int32, String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            proc.arguments = args
            proc.environment = env
            proc.standardInput = FileHandle.nullDevice
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = out
            guard (try? proc.run()) != nil else { return (-1, L("cannot launch claude")) }
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            proc.waitUntilExit()
            return (proc.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        _ = run(["mcp", "remove", "-s", "user", name])
        let (status, text) = run(["mcp", "add-json", "-s", "user", name, String(decoding: data, as: UTF8.self)])
        // Check: the profile's user scope does carry the new command.
        let now = MCPDeclarationFile.userServers(p.file)[name]
        guard status == 0, now?["command"] as? String == entry["command"] as? String,
              now?["args"] as? [String] == entry["args"] as? [String] else {
            return (false, L(format: "%@: %@", p.label, text.isEmpty ? L("declaration not replaced") : text))
        }
        return (true, L(format: "%@: %@ declared", p.label, name))
    }

    /// Writes the file keeping its permissions; a `<file>.agt-bak` copy is kept before the first write.
    public static func write(_ text: String, to url: URL) throws {
        let fm = FileManager.default
        let bak = url.appendingPathExtension("agt-bak")
        if !fm.fileExists(atPath: bak.path) {
            try fm.copyItem(at: url, to: bak)
            // The copy holds the same keys as the file: readable by its owner only.
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bak.path)
        }
        // The new file is created as 0600 next to the target, gets the old one's permissions, then replaces it: it is
        // never more open than the old one. A symbolic link is followed, not replaced.
        let target = url.resolvingSymlinksInPath()
        let perms = ((try? fm.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o600
        let tmp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).agt-\(getpid())")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: tmp.path]) }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try h.write(contentsOf: Data(text.utf8))
            guard fchmod(fd, mode_t(perms)) == 0, fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tmp.path]) }
            try h.close()
            guard rename(tmp.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path]) }
        } catch {
            try? h.close(); unlink(tmp.path)
            throw error
        }
    }
}

/// Position-based reading of JSON text, to modify a file without rewriting it entirely.
enum JSONText {
    struct Member { let key: String; let keyRange: Range<Int>; let value: Range<Int> }

    static func skipWS(_ b: [UInt8], _ i: Int) -> Int? {
        var i = i
        while i < b.count, [0x20, 0x09, 0x0A, 0x0D].contains(b[i]) { i += 1 }
        return i
    }

    /// End (exclusive) of the string starting with the quote at `i`.
    static func stringEnd(_ b: [UInt8], _ i: Int) -> Int? {
        var j = i + 1
        while j < b.count {
            if b[j] == UInt8(ascii: "\\") { j += 2; continue }
            if b[j] == UInt8(ascii: "\"") { return j + 1 }
            j += 1
        }
        return nil
    }

    /// End (exclusive) of the value starting at `i`.
    static func valueEnd(_ b: [UInt8], _ i: Int) -> Int? {
        guard i < b.count else { return nil }
        switch b[i] {
        case UInt8(ascii: "\""): return stringEnd(b, i)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0, j = i
            while j < b.count {
                switch b[j] {
                case UInt8(ascii: "\""): guard let e = stringEnd(b, j) else { return nil }; j = e; continue
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    if depth == 0 { return j + 1 }
                default: break
                }
                j += 1
            }
            return nil
        default:
            var j = i
            while j < b.count, ![UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x09, 0x0A, 0x0D].contains(b[j]) { j += 1 }
            return j
        }
    }

    /// Members of the object starting with the brace at `start`.
    static func members(_ b: [UInt8], object start: Int) -> [Member]? {
        var out: [Member] = []
        guard var i = skipWS(b, start + 1) else { return nil }
        if i < b.count, b[i] == UInt8(ascii: "}") { return out }
        while i < b.count {
            guard b[i] == UInt8(ascii: "\""), let ke = stringEnd(b, i),
                  let key = try? JSONDecoder().decode(String.self, from: Data(b[i..<ke])),
                  let colon = skipWS(b, ke), colon < b.count, b[colon] == UInt8(ascii: ":"),
                  let vs = skipWS(b, colon + 1), let ve = valueEnd(b, vs), let after = skipWS(b, ve), after < b.count else { return nil }
            out.append(Member(key: key, keyRange: i..<ke, value: vs..<ve))
            if b[after] == UInt8(ascii: "}") { return out }
            guard b[after] == UInt8(ascii: ","), let next = skipWS(b, after + 1) else { return nil }
            i = next
        }
        return nil
    }

    /// Indentation of the line containing `pos`, if `pos` has only spaces before it on its line.
    static func indent(_ b: [UInt8], before pos: Int) -> String? {
        var j = pos
        while j > 0, b[j - 1] == 0x20 || b[j - 1] == 0x09 { j -= 1 }
        guard j == 0 || b[j - 1] == 0x0A else { return nil }
        return String(decoding: b[j..<pos], as: UTF8.self)
    }

    static func encode(_ s: String) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: try e.encode(s), as: UTF8.self)
    }

    /// String array in the existing format: on several lines if the original value was
    /// (or if the member is on its own line and there was no array), otherwise on one line.
    static func array(_ items: [String], like b: [UInt8], at m: Member) -> String {
        let enc = items.map { (try? encode($0)) ?? "\"\"" }
        let original = b[m.value]
        let multiline = m.key == "args" ? original.contains(0x0A) : indent(b, before: m.keyRange.lowerBound) != nil
        guard multiline, !items.isEmpty, let base = indent(b, before: m.keyRange.lowerBound) else {
            return "[" + enc.joined(separator: ", ") + "]"
        }
        let unit = base.hasPrefix("\t") ? "\t" : "  "
        return "[\n" + enc.map { base + unit + $0 }.joined(separator: ",\n") + "\n" + base + "]"
    }
}
