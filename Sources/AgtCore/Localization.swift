import Foundation

/// Interface language. The code is written in English and its English strings serve as keys: in English, a
/// string is returned as is; in French, it is looked up in the app bundle's `fr.lproj/Localizable.strings`, and
/// returned in English if it is not there.
///
/// SwiftUI translates `Text("…")` literals on its own (keys in `%lld`, `%@` format for interpolations);
/// `L()` is for strings held in a variable (`Text(p.label)`), and for the daemon and the CLI, which run from
/// `Contents/MacOS` and `Contents/Helpers`: the table is looked up in the `.app` bundle that contains them.
public enum Lang {
    /// `fr` or `en`. `AGT_LANG` forces the language (tests, screenshots); otherwise the first macOS language the
    /// app knows, English by default.
    public static let current: String = resolve(env: ProcessInfo.processInfo.environment["AGT_LANG"],
                                                 preferred: Locale.preferredLanguages)

    static func resolve(env: String?, preferred: [String]) -> String {
        if let e = env?.lowercased(), e.hasPrefix("en") || e.hasPrefix("fr") { return String(e.prefix(2)) }
        for p in preferred {
            if p.hasPrefix("fr") { return "fr" }
            if p.hasPrefix("en") { return "en" }
        }
        return "en"
    }

    /// Translation table of the chosen language: empty in English, the source language.
    nonisolated(unsafe) static var table: [String: String] = current == "en" ? [:] : load(current)

    /// `.app` bundle containing the executable (the app, the daemon or the CLI), otherwise `Bundle.main`.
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

    /// Reads a `.strings` file (text format of translation tables, UTF-8 or UTF-16).
    static func parse(_ url: URL) -> [String: String] {
        (NSDictionary(contentsOf: url) as? [String: String]) ?? [:]
    }

    public static func text(_ key: String) -> String { table[key] ?? key }

    /// Language of the strings actually rendered: English as long as the chosen language's table is missing
    /// (tests, `.build` executable outside the `.app` bundle), so that numbers and dates follow the text.
    public static var rendered: String { table.isEmpty ? "en" : current }

    /// Numbers and dates in the language of the strings, not in the system region.
    public static var locale: Locale { Locale(identifier: rendered == "en" ? "en_US" : "fr_FR") }
}

/// Interface string in the chosen language (see `Lang`).
public func L(_ key: String) -> String { Lang.text(key) }

/// Format string (`%@`, `%lld`, `%d`) in the chosen language.
public func L(format key: String, _ args: CVarArg...) -> String {
    String(format: Lang.text(key), locale: Lang.locale, arguments: args)
}
