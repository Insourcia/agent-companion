import AgtCore
import SwiftUI

/// Time at which a sleeping session is reopened for its scheduled wake-up (`ScheduledWake`), in the session list.
struct ScheduledWakeLabel: View {
    let at: Int64

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "alarm").font(.system(size: 10))
            Text(ScheduledWake.time(at)).font(Typo.numbers)
        }
        .cellForeground()
        .fixedSize()
        .help(L(format: "Claude Code scheduled a wake-up at %@: Agent Companion reopens the session two minutes before.", ScheduledWake.time(at)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(format: "wakes at %@", ScheduledWake.time(at)))
    }
}

/// Same, in the session's sheet, with a way to leave it asleep.
struct ScheduledWakeRow: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let session: SessionSummary
    let at: Int64

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "alarm").foregroundStyle(theme.muted).accessibilityHidden(true)
            Text(L(format: "Reopens on its own for its wake-up scheduled at %@", ScheduledWake.time(at)))
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            Button("Cancel wake-up") { model.cancelScheduledWake(session.id) }
            .themedButton()
            .disabled(!model.daemonConnected)
            .help("The session is no longer reopened on its own. If you resume it before that time, Claude Code still runs its wake-up.")
            Spacer(minLength: 0)
        }
    }
}
