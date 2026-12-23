import Foundation

/// Background colours of an iTerm2 session, in macOS's light and dark appearances.
public struct ITermTheme: Equatable, Sendable {
    public struct Color: Equatable, Sendable {
        public var red: Double, green: Double, blue: Double
        public var p3: Bool

        public init(red: Double, green: Double, blue: Double, p3: Bool) {
            self.red = red; self.green = green; self.blue = blue; self.p3 = p3
        }

        public var css: String {
            let c = [red, green, blue].map { String(format: "%.4f", min(max($0, 0), 1)) }.joined(separator: " ")
            return "color(\(p3 ? "display-p3" : "srgb") \(c))"
        }

        /// True when light text reads better on it than dark text (WCAG relative luminance, equal contrast at 0.179).
        public var isDark: Bool {
            func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue) < 0.179
        }
    }

    public var light: Color
    public var dark: Color

    static let separateKey = "Use Separate Colors for Light and Dark Mode"
    static let keys = ["Background Color", "Background Color (Light)", "Background Color (Dark)", separateKey]

    /// From profile properties, each value in JSON. Nil without a usable background.
    init?(properties p: [String: String]) {
        func color(_ key: String) -> Color? {
            guard let json = p[key], let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let r = o["Red Component"] as? Double, let g = o["Green Component"] as? Double,
                  let b = o["Blue Component"] as? Double else { return nil }
            return Color(red: r, green: g, blue: b, p3: o["Color Space"] as? String == "P3")
        }
        let single = color("Background Color")
        let separate = ["true", "1"].contains(p[Self.separateKey] ?? "")
        guard let light = separate ? color("Background Color (Light)") ?? single : single,
              let dark = separate ? color("Background Color (Dark)") ?? single : single else { return nil }
        self.light = light; self.dark = dark
    }
}
