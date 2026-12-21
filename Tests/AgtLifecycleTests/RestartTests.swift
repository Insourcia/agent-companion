@testable import AgtLifecycle
import Testing

@Suite struct RestartTests {
    @Test func versionsCompareComponentByComponent() {
        #expect(Transfer.isOlder("2.1.353", than: "2.1.354") == true)
        #expect(Transfer.isOlder("2.1.354", than: "2.1.354") == false)
        #expect(Transfer.isOlder("2.1.99", than: "2.1.100") == true)
        #expect(Transfer.isOlder("2.2.0", than: "2.1.400") == false)
        #expect(Transfer.isOlder("2.1", than: "2.1.1") == true)
        #expect(Transfer.isOlder("?", than: "2.1.1") == nil)
    }

    @Test func modelArgumentRejectsShellCharacters() {
        #expect(Transfer.isModelArgument("opus"))
        #expect(Transfer.isModelArgument("claude-opus-5-5[1m]"))
        #expect(!Transfer.isModelArgument("opus; rm"))
        #expect(!Transfer.isModelArgument("$(x)"))
        #expect(!Transfer.isModelArgument(""))
    }
}
