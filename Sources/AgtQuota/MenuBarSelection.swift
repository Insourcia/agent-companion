import Foundation

/// Choice of quotas shown in the menu bar (`menubar.quotas` setting), taken from Agent Burn Custom: empty =
/// automatic, `icone` = the icon alone, otherwise the chosen profiles, in the order they stack, top to bottom.
/// As in Agent Burn since dd954cc, this order belongs to the bar: it does not follow the tabs of the Quotas view,
/// and changing it does not reorder them.
public enum MenuBarSelection {
    /// Two values at most, one per line: beyond that, the bar item gets wider.
    public static let limit = 2
    public static let iconOnly = "icone"

    /// Saved profiles, in their order and without duplicates; empty in automatic mode, as for the icon alone.
    public static func chosen(_ saved: String) -> [Int64] {
        var seen = Set<Int64>()
        return saved.split(separator: ",")
            .compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
            .filter { seen.insert($0).inserted }
    }

    /// Profiles shown, top to bottom: the saved ones that still exist, in the saved order; if none
    /// are left, the automatic choice.
    public static func displayed(available: [Int64], saved: String, automatic: () -> [Int64]) -> [Int64] {
        if saved == iconOnly { return [] }
        let hits = chosen(saved).filter(available.contains)
        if !hits.isEmpty { return Array(hits.prefix(limit)) }
        return Array(automatic().prefix(limit))
    }

    /// Setting after checking or unchecking a profile: those already shown keep their line, an added profile goes
    /// at the bottom. Unchecking everything leaves the icon alone.
    public static func toggled(_ id: Int64, on: Bool, displayed: [Int64], saved: String) -> String {
        var ids = saved == iconOnly ? [] : displayed
        ids.removeAll { $0 == id }
        if on { ids.append(id) }
        return ids.isEmpty ? iconOnly : ids.prefix(limit).map(String.init).joined(separator: ",")
    }

    /// Setting that swaps the two lines, nil if there are not two. From automatic mode, the choice becomes
    /// explicit: the same two profiles, in the other order.
    public static func swapped(displayed: [Int64]) -> String? {
        guard displayed.count == 2 else { return nil }
        return displayed.reversed().map(String.init).joined(separator: ",")
    }
}
