import Foundation
@testable import AgtLive
import Testing

/// Entries of Claude Code's session registry (`<profile>/sessions/<pid>.json`).
@Suite struct RegistryTests {
    func entry(_ json: String) throws -> RegistryEntry { try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8)) }

    @Test func remoteControlProcessIsABridge() throws {
        let e = try entry(#"{"pid":52579,"sessionId":"d6b2e464","kind":"interactive","entrypoint":"sdk-cli","bridgeSessionId":"session_01"}"#)
        #expect(e.isRemoteBridge)
    }

    @Test func printModeProcessIsHeadless() throws {
        let e = try entry(#"{"pid":58600,"sessionId":"015b6595","kind":"interactive","entrypoint":"sdk-cli","cwd":"/private/tmp"}"#)
        #expect(e.isHeadless)
        #expect(!e.isRemoteBridge)
        #expect(try !entry(#"{"pid":1,"sessionId":"a","entrypoint":"cli"}"#).isHeadless)
    }

    @Test func terminalSessionIsNotABridge() throws {
        #expect(try !entry(#"{"pid":1,"sessionId":"a","entrypoint":"cli"}"#).isRemoteBridge)
        #expect(try !entry(#"{"pid":1,"sessionId":"a"}"#).isRemoteBridge)
    }

    @Test func transcriptIsFoundInAnyProjectFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("registry-\(UUID().uuidString)")
        let project = dir.appendingPathComponent("projects/-Users-x-run")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!Registry.hasTranscript("abc", configDir: dir.path))
        try Data().write(to: project.appendingPathComponent("abc.jsonl"))
        #expect(Registry.hasTranscript("abc", configDir: dir.path))
    }
}
