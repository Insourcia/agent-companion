import Foundation

/// Langue de l'interface. Le code est écrit en français et ses textes
/// français servent de clés : en français, un texte est rendu tel quel ; en anglais, il est cherché dans
/// `en.lproj/Localizable.strings` du paquet de l'app, et rendu en français s'il n'y est pas encore.
///
/// SwiftUI traduit seul les littéraux de `Text("…")` (clés au format `%lld`, `%@` pour les interpolations) ;
/// `L()` sert aux textes portés par une variable (`Text(p.label)`), au démon et au CLI, qui tournent depuis
/// `Contents/MacOS` et `Contents/Helpers` : la table est cherchée dans le paquet `.app` qui les contient.
public enum Lang {
    /// `fr` ou `en`. `AGT_LANG` force la langue (essais, captures) ; sinon la première langue de macOS que
    /// l'app connaît, le français par défaut.
    public static let current: String = resolve(env: ProcessInfo.processInfo.environment["AGT_LANG"],
                                                 preferred: Locale.preferredLanguages)

    static func resolve(env: String?, preferred: [String]) -> String {
        if let e = env?.lowercased(), e.hasPrefix("en") || e.hasPrefix("fr") { return String(e.prefix(2)) }
        for p in preferred {
            if p.hasPrefix("fr") { return "fr" }
            if p.hasPrefix("en") { return "en" }
        }
        return "fr"
    }

    nonisolated(unsafe) static var table: [String: String] = current == "fr" ? [:] : load(current)

    /// Paquet `.app` qui contient l'exécutable (l'app, le démon ou le CLI), sinon `Bundle.main`.
    static func appResources() -> URL? {
        if Bundle.main.bundleURL.pathExtension == "app" { return Bundle.main.resourceURL }
        var url = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath()
        while url.path != "/" {
            url.deleteLastPathComponent()
            if url.pathExtension == "app" { return url.appendingPathComponent("Contents/Resources") }
        }
        return nil
    }

    static func load(_ lang: String) -> [String: String] {
        guard let dir = appResources() else { return [:] }
        return parse(dir.appendingPathComponent("\(lang).lproj/Localizable.strings"))
    }

    /// Lit un `.strings` (format texte des tables de traduction, UTF-8 ou UTF-16).
    static func parse(_ url: URL) -> [String: String] {
        (NSDictionary(contentsOf: url) as? [String: String]) ?? [:]
    }

    public static func text(_ key: String) -> String { table[key] ?? key }

    /// Langue des textes vraiment rendus : le français tant que la table de la langue choisie manque
    /// (tests, exécutable de `.build` hors du paquet `.app`), pour que nombres et dates suivent le texte.
    public static var rendered: String { table.isEmpty ? "fr" : current }

    /// Nombres et dates dans la langue des textes, pas dans la région du système.
    public static var locale: Locale { Locale(identifier: rendered == "en" ? "en_US" : "fr_FR") }
}

/// Texte d'interface dans la langue choisie (voir `Lang`).
public func L(_ key: String) -> String { Lang.text(key) }

/// Texte à trous (`%@`, `%lld`, `%d`) dans la langue choisie.
public func L(format key: String, _ args: CVarArg...) -> String {
    String(format: Lang.text(key), locale: Lang.locale, arguments: args)
}
