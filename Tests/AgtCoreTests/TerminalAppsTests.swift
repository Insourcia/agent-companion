import AgtCore
import Testing

struct TerminalAppsTests {
    @Test func terminalsAreRecognizedByBundleID() {
        #expect(TerminalApps.contains("com.googlecode.iterm2"))
        #expect(TerminalApps.contains("com.apple.Terminal"))
        #expect(!TerminalApps.contains("com.google.Chrome"))
        #expect(!TerminalApps.contains(nil))
    }
}
