@testable import AgtLifecycle
import Foundation
import Testing

/// OSC 7501 record that lists a sleeping tab in iTerm2's Session Status tool.
@Suite struct ProgramStatusTests {
    @Test func idleRecordCarriesTheMessageInBase64() throws {
        let s = Lifecycle.programStatus(idle: "Put to sleep · agco wake 1234abcd --here")
        #expect(s.hasPrefix("\u{1b}]7501;state=idle:app=agent-companion:msg="))
        #expect(s.hasSuffix("\u{7}"))
        let b64 = String(s.dropFirst("\u{1b}]7501;state=idle:app=agent-companion:msg=".count).dropLast())
        let decoded = try #require(Data(base64Encoded: b64))
        #expect(String(decoding: decoded, as: UTF8.self) == "Put to sleep · agco wake 1234abcd --here")
    }

    @Test func controlCharactersAreDroppedAndLengthIsCapped() throws {
        let s = Lifecycle.programStatus(idle: "a\u{1b}b\u{7}c" + String(repeating: "é", count: 3000))
        let b64 = String(s.split(separator: "=", maxSplits: 3)[3].dropLast())
        let msg = String(decoding: try #require(Data(base64Encoded: b64)), as: UTF8.self)
        #expect(msg.hasPrefix("abc"))
        #expect(msg.utf8.count <= 2048)
    }

    @Test func clearRecord() {
        #expect(Lifecycle.programStatus(idle: nil) == "\u{1b}]7501;state=clear:app=agent-companion\u{7}")
    }
}
