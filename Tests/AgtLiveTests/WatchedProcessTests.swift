@testable import AgtLive
import Testing

/// Processes the watch may keep waiting for (`Registry.waitsBetweenTurns`).
@Suite struct WatchedProcessTests {
    @Test(arguments: [
        ([], true),
        (["--resume", "3f0c", "--permission-mode", "plan"], true),
        (["explain what claude -p does"], true),
        (["-p", "Reply READY", "--model", "haiku"], false),
        (["--print", "--output-format=json"], false),
        (["--output-format", "stream-json", "--verbose", "--input-format", "stream-json"], false),
        (["--print", "--sdk-url", "https://example.com/session", "--input-format", "stream-json"], true),
        (["--print", "--sdk-url=https://example.com/session"], true),
    ] as [([String], Bool)])
    func onlyProcessesThatStayOpenAreWatched(arguments: [String], watched: Bool) {
        #expect(Registry.waitsBetweenTurns(arguments: arguments) == watched)
    }
}
