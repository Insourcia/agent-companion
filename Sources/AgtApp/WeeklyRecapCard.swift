import AgtCore
import AgtRecapImage
import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// The recap's image, for the share menu: a PNG with the week in its file name.
struct RecapPNG: Transferable {
    let data: Data
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }
            .suggestedFileName { $0.name }
    }
}

/// Performance view: what Agent Companion did over the last seven days (`recap.weekly`), and an image of it to
/// share. Numbers only: the image never holds a session title, a folder or an account.
struct WeeklyRecapCard: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    @State private var recap: WeeklyRecap?
    @State private var png: Data?
    @State private var done: String?

    var body: some View {
        Group {
            if let recap, !recap.isEmpty {
                card(recap)
            } else if recap != nil {
                HStack(spacing: 6) {
                    Image(systemName: "calendar").foregroundStyle(theme.muted).accessibilityHidden(true)
                    Text(L("This week") + " · " + L("Nothing put to sleep or stopped over the last 7 days."))
                }
                .font(Typo.secondary).foregroundStyle(theme.muted)
            } else {
                Color.clear.frame(height: 0)
            }
        }
        // The numbers move with each sleep or stop: reread every two minutes while the view is shown.
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(120))
            }
        }
        .onChange(of: theme.isDark) { render() }
    }

    func load() async {
        guard let r = try? await model.client.call("recap.weekly"), let v = try? r.decode(WeeklyRecap.self) else { return }
        guard v != recap else { return }
        recap = v
        render()
    }

    /// The image follows the app's theme: light on a light theme, dark on the dark ones.
    func render() {
        guard let recap, !recap.isEmpty else { png = nil; return }
        png = RecapImage.png(recap, icon: NSApp.applicationIconImage, dark: theme.isDark)
    }

    func card(_ r: WeeklyRecap) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("This week").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Text(r.dateRange()).font(Typo.secondary).foregroundStyle(theme.muted)
                if let note = r.partialNote { Text(note).font(.system(size: 11)).foregroundStyle(theme.muted) }
                Spacer()
                if let done { Text(done).font(.system(size: 11)).foregroundStyle(theme.ok) }
                shareMenu(r)
            }
            HStack(alignment: .top, spacing: 14) {
                ForEach(Array(r.lines.enumerated()), id: \.offset) { _, l in stat(l) }
            }
            Label("The image holds numbers only: no session title, folder, project or account name.", systemImage: "eye.slash")
                .font(.system(size: 11)).foregroundStyle(theme.muted)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
    }

    func stat(_ l: WeeklyRecap.Line) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(l.label).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
            Text(l.value).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(theme.text)
                .lineLimit(1).minimumScaleFactor(0.6)
            if let d = l.detail {
                Text(d).font(.system(size: 11)).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    func shareMenu(_ r: WeeklyRecap) -> some View {
        Menu("Share image…") {
            if let png {
                ShareLink(item: RecapPNG(data: png, name: RecapImage.fileName(r)),
                          preview: SharePreview(L("Agent Companion: this week"), image: Image(nsImage: NSImage(data: png) ?? NSImage()))) {
                    Label("Share…", systemImage: "square.and.arrow.up")
                }
                Button("Copy image") { copy(png) }
                Button("Save image…") { save(png, name: RecapImage.fileName(r)) }
            }
        }
        .menuStyle(.borderlessButton).fixedSize()
        .disabled(png == nil)
        .help("A 1200 × 675 picture of these numbers, the size X and Reddit show whole.")
    }

    func copy(_ png: Data) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(png, forType: .png)
        flash(L("Image copied."))
    }

    func save(_ png: Data, name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try png.write(to: url, options: .atomic)
            flash(L("Image saved."))
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    func flash(_ text: String) {
        done = text
        Task {
            try? await Task.sleep(for: .seconds(4))
            if done == text { done = nil }
        }
    }
}

/// Snapshot scene (`vue:recap-image`): the image as the share menu makes it, shown and written as
/// `recap-image-export.png` next to the snapshots.
struct RecapImageScene: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    let dir: URL
    @State private var recap: WeeklyRecap?

    var body: some View {
        Group {
            if let recap { RecapImageView(recap: recap, icon: NSApp.applicationIconImage, dark: theme.isDark) } else { Color.clear }
        }
        .task {
            guard let r = try? await model.client.call("recap.weekly"), let v = try? r.decode(WeeklyRecap.self) else { return }
            recap = v
            if let png = RecapImage.png(v, icon: NSApp.applicationIconImage, dark: theme.isDark) {
                try? png.write(to: dir.appendingPathComponent("recap-image-export.png"))
            }
        }
    }
}
