import AgtCore
@testable import AgtLifecycle
import Foundation
import Testing

/// Screens of Claude Code 2.1.358, as a terminal shows them (2026-12-31).
@Suite struct EffortSwitchTests {
    static let idle = """








    ────────────────────────────────────────────────────────────────────────────────────────────────────────────────
    ❯
    ────────────────────────────────────────────────────────────────────────────────────────────────────────────────
      ⏵⏵ bypass permissions on (shift+tab to cycle)
    """
    static let draft = """







    ────────────────────────────────────────────────────────────────────────────────────────────────────────────────
    ❯ line one
      line two
    ────────────────────────────────────────────────────────────────────────────────────────────────────────────────
      ⏵⏵ bypass permissions on (shift+tab to cycle)
    """
    static let typed = """






      ❯ /effort                     Set the model's effort level
        /code-review                Review the current diff or a PR for bugs
    ────────────────────────────────────────────────────────────────────────────────────────────────────────────────
    ❯ /effort
    ────────────────────────────────────────────────────────────────────────────────────────────────────────────────
      ⏵⏵ bypass permissions on (shift+tab to cycle)
    """
    static let slider = """



    ▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
      Effort

                                           Faster                             Smarter
                                           ──────────────────────────────▲───────────      Ultracode  off
                                           low     medium     high     xhigh      max      tab to toggle


      ←/→ to adjust · s to use this session only · enter to save · esc to cancel
    """
    static let medium = """



    ▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
      Effort

                                           Faster                             Smarter
                                           ──────────▲───────────────────────────────      Ultracode  off
                                           low     medium     high     xhigh      max      tab to toggle


      ←/→ to adjust · s to use this session only · enter to save · esc to cancel
    """
    static let question = """
    Do you want to proceed?
    ❯ 1. Yes
      2. No
    """

    @Test func thePromptIsReadFromTheScreen() {
        #expect(EffortScreen.prompt(Self.idle) == "")
        #expect(EffortScreen.prompt(Self.draft) == "line one\nline two")
        #expect(EffortScreen.prompt(Self.typed) == "/effort")
        #expect(EffortScreen.prompt(Self.slider) == nil)
        #expect(EffortScreen.prompt(Self.question) == nil)
        #expect(EffortScreen.prompt("~/Code %") == nil)
    }

    @Test func theSliderIsReadFromTheScreen() {
        #expect(EffortScreen.slider(Self.slider) == .init(levels: ["low", "medium", "high", "xhigh", "max"], current: "xhigh", sessionOnly: true))
        #expect(EffortScreen.slider(Self.medium)?.current == "medium")
        #expect(EffortScreen.slider(Self.idle) == nil)
    }

    /// Plays Claude Code: what a key does to the screen, and what would have reached the model.
    final class Fake {
        var text = "", stash: String?, level = 3, open = false, sent: [String] = [], saved = false
        var dialog = false, swallow = false, sessionOnly = true
        static let names = ["low", "medium", "high", "xhigh", "max"], columns = [1, 10, 20, 30, 40]

        func screen() -> String {
            if dialog { return EffortSwitchTests.question }
            if open {
                var bar = Array(repeating: "─", count: 45); bar[Self.columns[level]] = "▲"
                return "  Effort\n\n  Faster\n" + bar.joined() + "\nlow     medium     high     xhigh      max\n\n"
                    + (sessionOnly ? "s to use this session only · enter to save" : "enter to save")
            }
            let rule = String(repeating: "─", count: 40)
            return rule + "\n❯\u{a0}" + text + "\n" + rule
        }

        func key(_ k: String) {
            if open {
                if k == "s" { open = false; text = stash ?? ""; stash = nil } else if k == "\u{1b}" { open = false; level = 3 }
                else if k == "\r" { saved = true; open = false }
                else { level = min(4, max(0, level + k.components(separatedBy: "\u{1b}[C").count - k.components(separatedBy: "\u{1b}[D").count)) }
                return
            }
            switch k {
            case "\u{13}": if text.isEmpty { text = stash ?? ""; stash = nil } else { stash = text; text = "" }
            case "\r": if text == "/effort" { text = ""; open = true } else { sent.append(text); text = "" }
            default:
                if k.hasPrefix("\u{7f}") { text = String(text.dropLast(k.count)) } else { text += swallow ? "x" + k : k }
            }
        }

        var keys: EffortSwitch {
            var e = EffortSwitch(read: { self.screen() }, send: { self.key($0) })
            e.pause = { _ in }
            return e
        }
    }

    @Test func eachLevelIsSetForTheSessionOnly() throws {
        for (i, l) in Fake.names.enumerated() {
            let f = Fake()
            #expect(try f.keys.apply(l) == false)
            #expect(f.level == i && !f.open && !f.saved && f.sent.isEmpty)
        }
    }

    @Test func anUnsentDraftIsKeptAndNeverSent() throws {
        let f = Fake(); f.text = "my draft"
        #expect(try f.keys.apply("low"))
        #expect(f.level == 0 && f.text == "my draft" && f.sent.isEmpty)
        #expect(try f.keys.say("Continue.") == false)
        #expect(f.sent.isEmpty)
    }

    @Test func nothingIsConfirmedOnAnUnexpectedScreen() {
        let asked = Fake(); asked.dialog = true
        #expect(throws: EffortSwitch.Failure.noPrompt) { try asked.keys.apply("low") }
        #expect(asked.text.isEmpty && asked.sent.isEmpty)
        // Someone types at the same moment: the command is taken back, nothing is sent.
        let mixed = Fake(); mixed.swallow = true
        #expect(throws: EffortSwitch.Failure.mixedInput) { try mixed.keys.apply("low") }
        #expect(mixed.text == "x" && mixed.sent.isEmpty)
        // A version whose slider only saves the default is left alone.
        let old = Fake(); old.sessionOnly = false
        #expect(throws: EffortSwitch.Failure.notOffered) { try old.keys.apply("low") }
        #expect(!old.open && !old.saved && old.level == 3)
    }

    @Test func aMessageGoesToAnEmptyPrompt() throws {
        let f = Fake()
        #expect(try f.keys.say("Continue."))
        #expect(f.sent == ["Continue."])
    }

    @Test func theOldLevelIsRememberedUntilItIsBack() {
        func after(_ old: Transfer.EffortRecord?, _ from: String?, _ to: String) -> Transfer.EffortRecord? {
            Transfer.effortRecord(after: old, from: from, to: to, at: 10, pid: 1, profileID: 2, resetsAt: nil)
        }
        let r = after(nil, "xhigh", "medium")
        #expect(r?.from == "xhigh" && r?.to == "medium")
        #expect(after(r, "medium", "low")?.from == "xhigh")
        #expect(after(r, "medium", "xhigh") == nil)
        #expect(after(nil, "low", "high") == nil)
        #expect(after(nil, nil, "low") == nil)
    }

    @Test func theCurrentLevelFollowsTheLastAnswer() {
        let r = Transfer.EffortRecord(session: "s", from: "xhigh", to: "low", at: 100, pid: 1, profileID: 2)
        #expect(Transfer.currentEffort(answer: ("xhigh", 50), record: r, pid: 1).effort == "low")
        #expect(Transfer.currentEffort(answer: ("xhigh", 150), record: r, pid: 1).effort == "low", "the turn in progress ends on the old one")
        #expect(Transfer.currentEffort(answer: ("low", 150), record: r, pid: 1).record == r)
        let changed = Transfer.currentEffort(answer: ("high", 150), record: r, pid: 1)
        #expect(changed.effort == "high" && changed.record == nil, "changed by the user since")
        #expect(Transfer.currentEffort(answer: ("xhigh", 150), record: r, pid: 9).record == nil, "resumed: another process, back on the default")
    }

    @Test func modelsThatKeepTheirCache() {
        for m in ["claude-opus-5-6", "claude-opus-5-5[1m]", "claude-sonnet-5-6", "claude-haiku-5-5", "claude-fable-5-1", "claude-opus-6"] { #expect(EffortLevel.keepsCache(model: m), "\(m)") }
        for m in ["claude-opus-5", "claude-opus-5-20270101", "claude-sonnet-4-6", "claude-fable-5", "kimi-k3"] { #expect(!EffortLevel.keepsCache(model: m), "\(m)") }
    }
}
