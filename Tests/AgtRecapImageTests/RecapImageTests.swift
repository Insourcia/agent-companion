import AgtCore
import AgtRecapImage
import AppKit
import Foundation
import Testing

/// The weekly recap's image renders off screen, at the size X and Reddit show, in both appearances.
@Suite struct RecapImageTests {
    static func sample() -> WeeklyRecap {
        var r = WeeklyRecap(from: 1_796_000_000_000 - WeeklyRecap.window, to: 1_796_000_000_000)
        r.sleeps = 12; r.sleeps_manual = 4; r.sleeps_auto = 8
        r.sleep_freed_manual_bytes = 9_000_000_000; r.sleep_freed_auto_bytes = 21_000_000_000
        r.sleep_freed_bytes = 30_000_000_000
        r.wakes = 9
        r.leftover_stops = 7; r.leftover_stops_manual = 5; r.leftover_stops_auto = 2; r.leftover_processes = 23
        r.leftover_freed_bytes = 8_300_000_000
        r.freed_bytes = r.sleep_freed_bytes + r.leftover_freed_bytes
        return r
    }

    @Test @MainActor func rendersAPNGAtTheSharedSize() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-recap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for dark in [false, true] {
            let png = try #require(RecapImage.png(Self.sample(), icon: NSImage(systemSymbolName: "moon.stars", accessibilityDescription: nil), dark: dark))
            let url = dir.appendingPathComponent(dark ? "dark.png" : "light.png")
            try png.write(to: url)
            let rep = try #require(NSBitmapImageRep(data: try Data(contentsOf: url)))
            #expect(rep.pixelsWide == 2400 && rep.pixelsHigh == 1350)
            #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        }
        let one = try #require(RecapImage.png(Self.sample(), icon: nil, dark: false, scale: 1))
        let rep = try #require(NSBitmapImageRep(data: one))
        #expect(rep.pixelsWide == 1200 && rep.pixelsHigh == 675)
        #expect(RecapImage.fileName(Self.sample()).hasPrefix("agent-companion-week-") && RecapImage.fileName(Self.sample()).hasSuffix(".png"))
    }
}
