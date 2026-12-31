import AgtCore
import Foundation

/// Changing the effort of an open Claude Code session from outside, through its own `/effort` slider: `s` there applies
/// the level to this session only, while `/effort low` typed in full also becomes the profile's default.
///
/// Every key is sent after reading the screen, and nothing is confirmed unless the expected step is on it: typed
/// blindly, the command would be sent to the model along with an unsent draft. Checked on 2.1.358 (2026-12-31), idle and
/// in the middle of a turn. An unsent draft is stashed (`Ctrl+S`), and Claude Code puts it back by itself afterwards.
public enum EffortScreen {
    public struct Slider: Equatable, Sendable {
        public var levels: [String]
        /// Level under the marker.
        public var current: String?
        /// Offers `s`, "this session only".
        public var sessionOnly: Bool
    }

    static func lines(_ screen: String) -> [String] {
        screen.replacingOccurrences(of: "\u{a0}", with: " ").components(separatedBy: .newlines)
    }

    static func isRule(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).hasPrefix("───") }

    /// Text in the input box, empty when there is none; nil when no input box shows (dialog, menu, shell, scrolled back).
    public static func prompt(_ screen: String) -> String? {
        let l = lines(screen)
        for i in l.indices.dropFirst().reversed() where l[i].hasPrefix("❯") && isRule(l[i - 1]) {
            guard let end = l[(i + 1)...].firstIndex(where: isRule) else { continue }
            return ([String(l[i].dropFirst())] + l[(i + 1)..<end]).map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    public static func slider(_ screen: String) -> Slider? {
        let l = lines(screen)
        guard let m = l.lastIndex(where: { $0.contains("▲") && $0.contains("──") }), m + 1 < l.count,
              l[..<m].suffix(5).contains(where: { $0.trimmingCharacters(in: .whitespaces) == "Effort" }) else { return nil }
        let marker = Array(l[m]).firstIndex(of: "▲")!
        var levels: [(String, Double)] = [], word = "", start = 0
        for (i, c) in (Array(l[m + 1]) + [" "]).enumerated() {
            if c != " " { if word.isEmpty { start = i }; word.append(c); continue }
            if EffortLevel.order.contains(word) { levels.append((word, Double(start + i - 1) / 2)) }
            word = ""
        }
        guard !levels.isEmpty else { return nil }
        let near = levels.min { abs($0.1 - Double(marker)) < abs($1.1 - Double(marker)) }
        return Slider(levels: levels.map(\.0), current: near?.0,
                      sessionOnly: l[(m + 1)...].contains { $0.contains("s to use this session only") })
    }
}

public struct EffortSwitch {
    public enum Failure: Error, Equatable { case noPrompt, mixedInput, noSlider, notOffered, notConfirmed }

    /// Visible text of the tab.
    public var read: () throws -> String
    public var send: (String) throws -> Void
    public var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }

    public init(read: @escaping () throws -> String, send: @escaping (String) throws -> Void) { self.read = read; self.send = send }

    static let command = "/effort"
    static let stash = "\u{13}", escape = "\u{1b}", erase = "\u{7f}", left = "\u{1b}[D", right = "\u{1b}[C"

    private func wait(_ ok: (String) -> Bool) throws -> Bool {
        for i in 0..<15 {
            if i > 0 { pause(0.2) }
            if ok(try read()) { return true }
        }
        return false
    }

    /// True when a draft was stashed on the way: the prompt holds it again.
    @discardableResult
    public func apply(_ level: String) throws -> Bool {
        guard let before = EffortScreen.prompt(try read()) else { throw Failure.noPrompt }
        // A grey suggestion reads like a draft: stashing does nothing to it, and typing replaces it.
        let draft = !before.isEmpty
        if draft { try send(Self.stash); pause(0.4) }
        try send(Self.command)
        guard try wait({ EffortScreen.prompt($0) == Self.command }) else {
            try send(String(repeating: Self.erase, count: Self.command.count)); pause(0.3)
            if draft, EffortScreen.prompt(try read()) == "" { try send(Self.stash) }
            throw Failure.mixedInput
        }
        try send("\r")
        guard try wait({ EffortScreen.slider($0) != nil }), let s = EffortScreen.slider(try read()) else { throw try cancelled(.noSlider) }
        guard s.sessionOnly, let k = s.levels.firstIndex(of: level) else { throw try cancelled(.notOffered) }
        try send(String(repeating: Self.left, count: s.levels.count)); pause(0.2)
        if k > 0 { try send(String(repeating: Self.right, count: k)) }
        guard try wait({ EffortScreen.slider($0)?.current == level }) else { throw try cancelled(.notConfirmed) }
        try send("s")
        // An older model asks to confirm that its cache is lost: the input box does not come back, and that is a no.
        guard try wait({ EffortScreen.slider($0) == nil && EffortScreen.prompt($0) != nil }) else { throw try cancelled(.notConfirmed) }
        return draft
    }

    /// Sends a message to a session at its empty prompt. False when something is typed there.
    public func say(_ text: String) throws -> Bool {
        guard EffortScreen.prompt(try read()) == "" else { return false }
        try send(text)
        guard try wait({ EffortScreen.prompt($0) == text }) else { return false }
        try send("\r")
        return true
    }

    private func cancelled(_ f: Failure) throws -> Failure { try send(Self.escape); return f }
}
