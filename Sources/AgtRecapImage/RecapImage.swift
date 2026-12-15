import AgtCore
import AppKit
import SwiftUI

/// The weekly recap as an image to share (X, Reddit, Mastodon): app icon and name, the week, the numbers, and the
/// site at the bottom. Numbers only: no session title, folder, project or account ever goes into it.
public struct RecapImageView: View {
    public let recap: WeeklyRecap
    public let icon: NSImage?
    public let dark: Bool

    public init(recap: WeeklyRecap, icon: NSImage?, dark: Bool) {
        self.recap = recap
        self.icon = icon
        self.dark = dark
    }

    struct Palette {
        let top, bottom, panel, line, text, muted, accent: Color

        static let light = Palette(top: .rgb(0xFFFFFF), bottom: .rgb(0xEEF2F8), panel: .rgb(0xFFFFFF), line: .rgb(0xDDE1E7),
                                   text: .rgb(0x16181C), muted: .rgb(0x5B6472), accent: .rgb(0x1F5FD1))
        static let dark = Palette(top: .rgb(0x232323), bottom: .rgb(0x161616), panel: .rgb(0x2A2A2A), line: .rgb(0x383838),
                                  text: .rgb(0xECECEC), muted: .rgb(0xB4B4B4), accent: .rgb(0x62AEFF))
    }

    var p: Palette { dark ? .dark : .light }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Spacer(minLength: 24)
            hero
            Spacer(minLength: 24)
            HStack(spacing: 20) {
                tile(recap.sleepLine, symbol: "moon.zzz.fill")
                tile(recap.leftoverLine, symbol: "xmark.circle.fill")
                tile(recap.wakeLine, symbol: "sunrise.fill")
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 20)
            HStack {
                Text(verbatim: L("A Mac companion app for running many Claude Code sessions across several accounts.")).font(.system(size: 18)).foregroundStyle(p.muted)
                Spacer()
                Text(verbatim: "agentcompanion.app")
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(p.accent)
            }
        }
        .padding(.horizontal, 64)
        .padding(.vertical, 52)
        .frame(width: RecapImage.size.width, height: RecapImage.size.height, alignment: .topLeading)
        .background(LinearGradient(colors: [p.top, p.bottom], startPoint: .top, endPoint: .bottom))
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    var header: some View {
        HStack(alignment: .center, spacing: 18) {
            if let icon {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: 76, height: 76)
            }
            Text(verbatim: "Agent Companion").font(.system(size: 34, weight: .semibold)).foregroundStyle(p.text)
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(verbatim: L("This week")).font(.system(size: 30, weight: .semibold)).foregroundStyle(p.text)
                Text(verbatim: recap.dateRange()).font(.system(size: 21)).foregroundStyle(p.muted)
            }
        }
    }

    var hero: some View {
        let m = recap.memoryLine
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: m.label).font(.system(size: 26, weight: .medium)).foregroundStyle(p.muted)
            Text(verbatim: m.value).font(.system(size: 108, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(p.text).lineLimit(1).minimumScaleFactor(0.5)
            if let d = m.detail {
                Text(verbatim: d).font(.system(size: 20)).foregroundStyle(p.muted).lineLimit(1).minimumScaleFactor(0.7)
            }
        }
    }

    func tile(_ l: WeeklyRecap.Line, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).foregroundStyle(p.accent)
                Text(verbatim: l.label).font(.system(size: 19, weight: .medium)).foregroundStyle(p.muted)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            Text(verbatim: l.value).font(.system(size: 56, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(p.text).lineLimit(1).minimumScaleFactor(0.5)
            Text(verbatim: l.detail ?? " ").font(.system(size: 16)).foregroundStyle(p.muted)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(p.panel))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(p.line))
    }
}

@MainActor
public enum RecapImage {
    /// 16:9, the size X and Reddit show without cropping.
    public static let size = CGSize(width: 1200, height: 675)

    /// PNG of the recap; `scale` 2 gives 2400 × 1350 pixels, sharp on a Retina screen.
    public static func png(_ recap: WeeklyRecap, icon: NSImage?, dark: Bool, scale: CGFloat = 2) -> Data? {
        let renderer = ImageRenderer(content: RecapImageView(recap: recap, icon: icon, dark: dark))
        renderer.scale = scale
        renderer.proposedSize = ProposedViewSize(size)
        guard let cg = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    /// "agent-companion-week-2026-12-05.png": the last day of the week.
    public static func fileName(_ recap: WeeklyRecap) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return "agent-companion-week-\(f.string(from: Date(timeIntervalSince1970: Double(recap.to) / 1000))).png"
    }
}

extension Color {
    static func rgb(_ v: UInt32) -> Color {
        Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}
