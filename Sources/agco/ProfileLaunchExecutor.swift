import AgtCore
import Foundation

/// Replaces the current process with Claude Code, with the selected profile's borrowed token injected from the Keychain.
/// No token is printed, passed as an argument, or included in an error.
enum ProfileLaunchExecutor {
    static func exec(configDir: String, arguments: [String]) -> Never {
        guard let binary = ClaudeCLI.binary() else { fail(L("claude binary not found"), code: Exit.error) }
        let env = ProfileLaunch.environment(configDir: configDir)
        for (key, _) in ProcessInfo.processInfo.environment where env[key] == nil {
            if key.hasPrefix("CLAUDE") || key.hasPrefix("ANTHROPIC") || key.hasPrefix("AGT_") || key.hasPrefix("AI_AGENT") {
                unsetenv(key)
            }
        }
        for (key, value) in env { setenv(key, value, 1) }
        let args = [binary] + arguments
        var argv = args.map { strdup($0) } + [nil]
        execv(binary, &argv)
        fail(L(format: "cannot launch claude (errno %lld)", Int64(errno)), code: Exit.error)
    }
}
