import Foundation

/// Secret-free command lines and environment for profiles whose OAuth token is lent by a colleague.
/// The token is read from the Keychain only by `agco profiles launch`, never interpolated into a command.
public enum ProfileLaunch {
    public static func agcoBinary() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let executable = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath()
        let candidates = [
            executable.deletingLastPathComponent().appendingPathComponent("agco").path,
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agco").path,
            "\(home)/.local/bin/agco", "/opt/homebrew/bin/agco", "/usr/local/bin/agco",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func prefix(configDir: String, agco explicitAgco: String? = nil,
                              secrets: AccountLoanSecrets = AccountLoanSecrets()) -> String {
        let ordinary = "CLAUDE_CONFIG_DIR=\(shellQuoted(configDir)) claude"
        guard secrets.isLoanProfile(configDir: configDir), let agco = explicitAgco ?? agcoBinary() else { return ordinary }
        return "\(shellQuoted(agco)) profiles launch --config-dir \(shellQuoted(configDir)) --"
    }

    public static func command(configDir: String, arguments: [String], agco explicitAgco: String? = nil,
                               secrets: AccountLoanSecrets = AccountLoanSecrets()) -> String {
        prefix(configDir: configDir, agco: explicitAgco, secrets: secrets)
            + (arguments.isEmpty ? "" : " " + arguments.map(shellQuoted).joined(separator: " "))
    }

    /// Environment for both interactive and headless launches. `ClaudeCLI.cleanEnvironment` first removes inherited Claude
    /// and Anthropic variables, so a token from another profile cannot leak into this one.
    public static func environment(configDir: String, base: [String: String] = ProcessInfo.processInfo.environment,
                                   secrets: AccountLoanSecrets = AccountLoanSecrets()) -> [String: String] {
        var env = ClaudeCLI.cleanEnvironment(configDir: configDir, base: base)
        if let token = secrets.token(configDir: configDir) { env["CLAUDE_CODE_OAUTH_TOKEN"] = token }
        return env
    }
}

extension AccountLoanSecrets {
    /// Metadata-only check used when building commands; it does not read or print the token.
    public func isLoanProfile(configDir: String) -> Bool {
        let norm = (configDir as NSString).standardizingPath
        return load().records.values.contains {
            $0.direction == .incoming && $0.status == .active && $0.configDir == norm
        }
    }
}
