import CoreServices
import Foundation

/// macOS quarantine attribute (`com.apple.quarantine`), the one a browser sets on a download: on
/// opening, Gatekeeper checks an app, disk image or script that came from elsewhere and asks for confirmation.
/// The daemon is not sandboxed: nothing sets it on its behalf.
public enum Quarantine {
    public static let attribute = "com.apple.quarantine"

    /// Marks `url` as coming from elsewhere. Returns `false` if the attribute could not be set (volume without
    /// extended attributes): the file stays, without the protection.
    @discardableResult
    public static func mark(_ url: URL, agent: String = "Agent Companion") -> Bool {
        var u = url
        var v = URLResourceValues()
        v.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
            kLSQuarantineAgentNameKey as String: agent,
        ]
        do { try u.setResourceValues(v) } catch {
            AgtLog.shared.info("quarantaine non posée sur \(url.lastPathComponent) : \(error.localizedDescription)")
            return false
        }
        return isMarked(url)
    }

    public static func isMarked(_ url: URL) -> Bool {
        getxattr(url.path, attribute, nil, 0, 0, 0) > 0
    }
}
