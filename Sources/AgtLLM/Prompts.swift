import Foundation

/// Task prompts (§7.2): `Resources/prompts/<type>.md`, embedded in the binary.
/// The first line carries the version (`<!-- version: journal-1 -->`), recorded with each run.
public enum Prompts {
    public struct Prompt: Sendable {
        public let version: String
        public let text: String
    }

    static func load(_ bytes: [UInt8]) -> Prompt {
        let s = String(decoding: bytes, as: UTF8.self)
        var lines = s.components(separatedBy: "\n")
        var version = "?"
        if let first = lines.first, first.hasPrefix("<!--"), let r = first.range(of: "version:") {
            version = first[r.upperBound...].replacingOccurrences(of: "-->", with: "").trimmingCharacters(in: .whitespaces)
            lines.removeFirst()
        }
        return Prompt(version: version, text: lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func prompt(_ t: TaskType) -> Prompt {
        switch t {
        case .title: return load(PackageResources.title_md)
        case .journal: return load(PackageResources.journal_md)
        case .retrospective: return load(PackageResources.retrospective_md)
        case .report: return load(PackageResources.report_md)
        case .cleanup: return load(PackageResources.cleanup_md)
        case .duplicates: return load(PackageResources.duplicates_md)
        case .export: return load(PackageResources.export_md)
        case .search: return load(PackageResources.search_md)
        }
    }

    /// Second phase of the model-assisted search: sorting the candidate sessions.
    public static var searchRanking: Prompt { load(PackageResources.search_ranking_md) }
}
