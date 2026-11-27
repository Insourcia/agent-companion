import AgtQuota
import Testing

/// Ordre des deux valeurs de la barre des menus (réglage `menubar.quotas`), repris d'Agent Burn Custom.
@Suite struct MenuBarSelectionTests {
    let available: [Int64] = [1, 2, 3]
    func auto() -> [Int64] { [1, 3] }

    @Test func theSavedOrderIsTheDisplayOrder() {
        // L'ordre enregistré l'emporte sur celui des onglets (1, 2, 3).
        #expect(MenuBarSelection.displayed(available: available, saved: "3,1", automatic: auto) == [3, 1])
        #expect(MenuBarSelection.displayed(available: available, saved: "2", automatic: auto) == [2])
        #expect(MenuBarSelection.displayed(available: available, saved: "", automatic: auto) == [1, 3])
        #expect(MenuBarSelection.displayed(available: available, saved: MenuBarSelection.iconOnly, automatic: auto) == [])
        // Un profil disparu est sauté ; s'il n'en reste aucun, l'automatique reprend.
        #expect(MenuBarSelection.displayed(available: available, saved: "9,2", automatic: auto) == [2])
        #expect(MenuBarSelection.displayed(available: available, saved: "9", automatic: auto) == [1, 3])
        // Doublons et surplus d'un réglage écrit à la main.
        #expect(MenuBarSelection.displayed(available: available, saved: "3, 3,2,1", automatic: auto) == [3, 2])
    }

    @Test func aCheckedProfileGoesToTheBottomAndTheOthersKeepTheirRow() {
        #expect(MenuBarSelection.toggled(1, on: true, displayed: [3], saved: "3") == "3,1")
        #expect(MenuBarSelection.toggled(3, on: false, displayed: [3, 1], saved: "3,1") == "1")
        #expect(MenuBarSelection.toggled(1, on: false, displayed: [1], saved: "1") == MenuBarSelection.iconOnly)
        // Depuis l'automatique, le choix devient explicite et garde les lignes affichées.
        #expect(MenuBarSelection.toggled(3, on: false, displayed: [1, 3], saved: "") == "1")
        #expect(MenuBarSelection.toggled(2, on: true, displayed: [], saved: MenuBarSelection.iconOnly) == "2")
    }

    @Test func swappingExchangesTheTwoRows() {
        #expect(MenuBarSelection.swapped(displayed: [1, 3]) == "3,1")
        #expect(MenuBarSelection.swapped(displayed: [2]) == nil)
        #expect(MenuBarSelection.swapped(displayed: []) == nil)
        let swapped = MenuBarSelection.swapped(displayed: MenuBarSelection.displayed(available: available, saved: "", automatic: auto))
        #expect(swapped.map { MenuBarSelection.displayed(available: available, saved: $0, automatic: auto) } == [3, 1])
    }
}
