import AgtCore
import Sparkle
import SwiftUI

/// Mises à jour de l'app par Sparkle 2 (écart 97). Seul un paquet publié en fait : `scripts/package-release.sh` y écrit
/// la clé publique EdDSA (`SUPublicEDKey`). Une copie construite sur ce Mac par `scripts/build-app.sh` se met à jour
/// par `git pull` puis `build-app.sh`. Le flux est celui que le paquet porte (`SUFeedURL`, les releases GitHub d'un
/// paquet publié par Insourcia), sinon celui du serveur de l'espace d'équipe auquel ce Mac est connecté
/// (`<serveur>/v1/mises-a-jour/appcast.xml`), pour une équipe qui publie ses propres paquets.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AppUpdater()

    enum State: Equatable {
        /// Construite sur ce Mac, ou instance de capture : Sparkle ne démarre pas.
        case localBuild
        /// Paquet publié sans espace d'équipe connecté : pas de flux à lire.
        case noSpace
        /// Sparkle lit ce flux.
        case active(URL)
        /// Sparkle a refusé de démarrer.
        case failed(String)
    }

    @Published private(set) var state: State
    @Published private(set) var canCheck = false

    private var controller: SPUStandardUpdaterController?
    private var feed: URL?
    private var canCheckObservation: NSKeyValueObservation?

    /// Paquet publié : la clé publique EdDSA est dans Info.plist.
    static var isReleaseBuild: Bool {
        !((Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String) ?? "").isEmpty
    }

    static var versionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? AgtIdentity.version
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return L(format: "%@ (build %@)", version, build)
    }

    /// `AGT_MAJ_FLUX` : flux imposé, à la place de celui de l'espace. Sert à essayer une version sur un flux d'essai
    /// avant de la publier. Il doit rester signé par la même clé : Sparkle refuse sinon le flux comme le paquet.
    private static let feedOverride = ProcessInfo.processInfo.environment["AGT_MAJ_FLUX"].flatMap { URL(string: $0) }

    /// Flux écrit dans le paquet par `package-release.sh` (`AGT_GITHUB_DEPOT`) : il passe avant celui de l'espace, car
    /// c'est l'éditeur du paquet qui sait où il publie la version suivante. HTTPS seulement.
    static let bundledFeed: URL? = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
        .flatMap { URL(string: $0) }.flatMap { $0.scheme == "https" ? $0 : nil }

    private override init() {
        state = Self.isReleaseBuild && !SceneSnapshots.active ? .noSpace : .localBuild
        super.init()
        if state == .noSpace, let url = Self.feedOverride ?? Self.bundledFeed { start(feed: url) }
    }

    private var updater: SPUUpdater? { controller?.updater }

    /// Adresses des espaces connectés (`espace.status`) : la première en HTTPS donne le flux. Sparkle démarre au
    /// premier flux trouvé ; s'il tourne déjà, le délégué rend la nouvelle adresse à la recherche suivante.
    /// Plus d'espace : plus de flux. Sparkle ne s'arrête pas une fois lancé, mais ses recherches planifiées échouent
    /// alors sans fenêtre, et le menu ne propose plus de recherche. Un paquet qui porte son flux ignore les espaces.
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

    /// Une recherche n'a de sens qu'avec un flux : sans lui, Sparkle répondrait par une alerte d'erreur.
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

/// App › Rechercher les mises à jour…, dans un paquet publié seulement.
struct CheckForUpdatesCommand: View {
    @ObservedObject private var updater = AppUpdater.shared

    var body: some View {
        if updater.state != .localBuild {
            Button("Rechercher les mises à jour…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckNow)
        }
    }
}

/// Réglages › Mises à jour.
struct UpdateSettings: View {
    @ObservedObject private var updater = AppUpdater.shared
    @AppStorage("settingsTab") private var tab = SettingsPane.misesajour.rawValue
    @Environment(\.theme) private var theme

    var body: some View {
        Form {
            Section {
                LabeledContent("Version installée") {
                    Text(AppUpdater.versionLabel).font(Typo.mono).textSelection(.enabled)
                }
                switch updater.state {
                case .localBuild:
                    LabeledContent("Mises à jour") { Text("par scripts/build-app.sh") }
                case .noSpace:
                    LabeledContent {
                        Button("Ouvrir Réglages › Équipe") { tab = SettingsPane.equipe.rawValue }
                    } label: {
                        Text("Aucun espace d'équipe connecté")
                        Text("Les nouvelles versions arrivent par le serveur de l'espace.")
                    }
                case .active(let feed):
                    Toggle("Rechercher chaque jour", isOn: Binding(
                        get: { updater.automaticallyChecks }, set: { updater.automaticallyChecks = $0 }))
                    Toggle("Télécharger et installer sans demander", isOn: Binding(
                        get: { updater.automaticallyInstalls }, set: { updater.automaticallyInstalls = $0 }))
                        .disabled(!updater.automaticallyChecks)
                    LabeledContent("Dernière recherche") {
                        Text(updater.lastCheck.map { $0.formatted(.relative(presentation: .named)) } ?? L("jamais"))
                    }
                    LabeledContent("Serveur") { Text(feed.host() ?? feed.absoluteString).font(Typo.monoSmall) }
                    LabeledContent {
                        Button("Rechercher maintenant") { updater.checkForUpdates() }.disabled(!updater.canCheckNow)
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
            L("Cette copie a été construite sur ce Mac : elle se met à jour par git pull puis scripts/build-app.sh. Les paquets publiés se mettent à jour seuls.")
        case .noSpace:
            L("Connecte ce Mac à un espace d'équipe : son serveur publie les nouvelles versions.")
        case .active:
            L("Chaque version est signée : l'app refuse un paquet dont la signature ne correspond pas à sa clé. Après une mise à jour, elle redémarre et relance le démon sur la nouvelle version.")
        case .failed:
            L("Sparkle n'a pas pu démarrer : les mises à jour se font à la main, en remplaçant l'app par la nouvelle version.")
        }
    }
}
