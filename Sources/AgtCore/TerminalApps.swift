/// Bundle identifiers of the terminals Agent Companion drives, shared by the daemon and the app.
public enum TerminalApps {
    public static let iterm = "com.googlecode.iterm2"
    public static let terminal = "com.apple.Terminal"

    public static func contains(_ bundleID: String?) -> Bool { bundleID == iterm || bundleID == terminal }
}
