import AgtCore
import Sparkle
import SwiftUI

/// App updates through Sparkle 2 (gap 97). Only a published package gets them: `scripts/package-release.sh` writes
/// the EdDSA public key (`SUPublicEDKey`) into it. A copy built on this Mac by `scripts/build-app.sh` is updated
/// with `git pull` then `build-app.sh`. The feed is the one the package carries (`SUFeedURL`, the GitHub releases of a
/// package published by Insourcia), otherwise that of the team space server this Mac is connected to
/// (`<serveur>/v1/mises-a-jour/appcast.xml`), for a team that publishes its own packages.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AppUpdater()

    enum State: Equatable {
        /// Built on this Mac, or screenshot instance: Sparkle does not start.
        case localBuild
        /// Published package with no team space connected: no feed to read.
        case noSpace
        /// Sparkle reads this feed.
        case active(URL)
        /// Sparkle refused to start.
        case failed(String)
    }

    @Published private(set) var state: State
    @Published private(set) var canCheck = false

    private var controller: SPUStandardUpdaterController?
    private var feed: URL?
    private var canCheckObservation: NSKeyValueObservation?

    /// Published package: the EdDSA public key is in Info.plist.
    static var isReleaseBuild: Bool {
        !((Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String) ?? "").isEmpty
    }

    static var versionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? AgtIdentity.version
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return L(format: "%@ (build %@)", version, build)
    }

    /// `AGT_MAJ_FLUX`: forced feed, instead of the space's. Used to try a version on a test feed
    /// before publishing it. It must still be signed with the same key: otherwise Sparkle rejects the feed as well as the package.
    private static let feedOverride = ProcessInfo.processInfo.environment["AGT_MAJ_FLUX"].flatMap { URL(string: $0) }

    /// Feed written into the package by `package-release.sh` (`AGT_GITHUB_DEPOT`): it takes precedence over the space's,
    /// because the package's publisher knows where it publishes the next version. HTTPS only.
    static let bundledFeed: URL? = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
        .flatMap { URL(string: $0) }.flatMap { $0.scheme == "https" ? $0 : nil }

    private override init() {
        state = Self.isReleaseBuild && !SceneSnapshots.active ? .noSpace : .localBuild
        super.init()
        if state == .noSpace, let url = Self.feedOverride ?? Self.bundledFeed { start(feed: url) }
    }

    private var updater: SPUUpdater? { controller?.updater }

    /// Addresses of connected spaces (`space.status`): the first HTTPS one gives the feed. Sparkle starts on the
    /// first feed found; if it is already running, the delegate returns the new address on the next check.
    /// No more space: no more feed. Sparkle does not stop once started, but its scheduled checks then fail
    /// without a window, and the menu no longer offers a check. A package that carries its feed ignores spaces.
    func use(servers: [String]) {
        guard state != .localBuild, Self.feedOverride == nil, Self.bundledFeed == nil else { return }
        guard let base = servers.lazy.compactMap({ URL(string: $0) }).first(where: { $0.scheme == "https" }) else {
            feed = nil
            state = .noSpace
            return
        }
        start(feed: base.appendingPathComponent("v1/mises-a-jour/appcast.xml"))
    }

    private func start(feed url: URL) {
        feed = url
        if controller != nil {
            state = .active(url)
            return
        }
        let c = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        do {
            try c.updater.start()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        controller = c
        canCheckObservation = c.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] u, _ in
            let can = u.canCheckForUpdates
            Task { @MainActor in self?.canCheck = can }
        }
        state = .active(url)
    }

    /// A check only makes sense with a feed: without one, Sparkle would answer with an error alert.
    var canCheckNow: Bool {
        guard case .active = state else { return false }
        return canCheck
    }

    func checkForUpdates() {
        guard canCheckNow else { return }
        controller?.checkForUpdates(nil)
    }

    var automaticallyChecks: Bool {
        get { updater?.automaticallyChecksForUpdates ?? false }
        set { objectWillChange.send(); updater?.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyInstalls: Bool {
        get { updater?.automaticallyDownloadsUpdates ?? false }
        set { objectWillChange.send(); updater?.automaticallyDownloadsUpdates = newValue }
    }

    var lastCheck: Date? { updater?.lastUpdateCheckDate }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        MainActor.assumeIsolated { feed?.absoluteString }
    }
}

/// App › Rechercher les mises à jour…, in a published package only.
struct CheckForUpdatesCommand: View {
    @ObservedObject private var updater = AppUpdater.shared

    var body: some View {
        if updater.state != .localBuild {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckNow)
        }
    }
}

/// Settings › Updates.
struct UpdateSettings: View {
    @ObservedObject private var updater = AppUpdater.shared
    @AppStorage("settingsTab") private var tab = SettingsPane.updates.rawValue
    @Environment(\.theme) private var theme

    var body: some View {
        Form {
            Section {
                LabeledContent("Installed version") {
                    Text(AppUpdater.versionLabel).font(Typo.mono).textSelection(.enabled)
                }
                switch updater.state {
                case .localBuild:
                    LabeledContent("Updates") { Text("through scripts/build-app.sh") }
                case .noSpace:
                    LabeledContent {
                        Button("Open Settings › Team") { tab = SettingsPane.team.rawValue }
                    } label: {
                        Text("No team space connected")
                        Text("New versions come from the space's server.")
                    }
                case .active(let feed):
                    Toggle("Check every day", isOn: Binding(
                        get: { updater.automaticallyChecks }, set: { updater.automaticallyChecks = $0 }))
                    Toggle("Download and install without asking", isOn: Binding(
                        get: { updater.automaticallyInstalls }, set: { updater.automaticallyInstalls = $0 }))
                        .disabled(!updater.automaticallyChecks)
                    LabeledContent("Last check") {
                        Text(updater.lastCheck.map { $0.formatted(.relative(presentation: .named)) } ?? L("never"))
                    }
                    LabeledContent("Server") { Text(feed.host() ?? feed.absoluteString).font(Typo.monoSmall) }
                    LabeledContent {
                        Button("Check Now") { updater.checkForUpdates() }.disabled(!updater.canCheckNow)
                    } label: {
                        EmptyView()
                    }
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(theme.bad)
                }
            } footer: {
                SettingsNote { Text(footer) }
            }
        }
        .formStyle(.grouped)
    }

    private var footer: String {
        switch updater.state {
        case .localBuild:
            L("This copy was built on this Mac: it updates through git pull, then scripts/build-app.sh. Published packages update themselves.")
        case .noSpace:
            L("Connect this Mac to a team space: its server publishes new versions.")
        case .active:
            L("Every version is signed: the app refuses a package whose signature does not match its key. After an update, it relaunches and restarts the daemon on the new version.")
        case .failed:
            L("Sparkle could not start: update by hand, by replacing the app with the new version.")
        }
    }
}
