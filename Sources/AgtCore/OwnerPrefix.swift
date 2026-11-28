import Foundation

/// Owner prefix placed in front of a session name (« RJ · Reprise du skill job-search ») so that a shared Remote
/// Control list says whose each session is. It stays in the name; the app's list dims it.
public enum OwnerPrefix {
    /// Splits « RJ · » from the rest of the name: initials (1 to 4 uppercase letters), the middle dot, then a
    /// non-empty name. Returns nil when the name does not have this shape.
    public static func split(_ name: String) -> (prefix: String, rest: String)? {
        guard let r = name.range(of: #"^\p{Lu}{1,4} · (?=\S)"#, options: .regularExpression) else { return nil }
        return (String(name[r]), String(name[r.upperBound...]))
    }
}
