import AgtCore
import AppKit
import SwiftUI

/// Performance view: commits and edits that sessions of the last 14 days left on this Mac only (`git.unpushed`),
/// with the command to push each branch and the folder holding each uncommitted edit.
struct UnpushedCard: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    @State private var report: Unpushed.Report?
    @State private var scanning = false
    @State private var copied: String?

    var body: some View {
        Group {
            if let r = report, !r.repos.isEmpty {
                card(r)
            } else if let r = report {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle").foregroundStyle(theme.ok).accessibilityHidden(true)
                    Text(L(format: "Every commit from the last %lld days is on a remote.", Int64(r.days)))
                    Spacer()
                    recheck
                }
                .font(Typo.secondary).foregroundStyle(theme.muted)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Looking for commits that are only on this Mac…")
                }
                .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        // The daemon keeps its scan 5 minutes: reading it every 5 minutes while the view is shown is enough.
        .task {
            while !Task.isCancelled {
                await load(refresh: false)
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    var recheck: some View {
        Button(scanning ? L("Checking…") : L("Check again")) { Task { await load(refresh: true) } }
            .buttonStyle(.link).disabled(scanning)
            .help("Reads the branches of each repository again, and asks each remote for its branches")
    }

    func load(refresh: Bool) async {
        // Screenshots (`AGT_SNAPSHOT_UNPUSHED=<file>`): a saved `git.unpushed` result, the demo has no repositories.
        if let f = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_UNPUSHED"], let d = FileManager.default.contents(atPath: f),
           let r = try? JSONDecoder().decode(Unpushed.Report.self, from: d) {
            report = r
            return
        }
        scanning = true
        defer { scanning = false }
        guard let v = try? await model.client.call("git.unpushed", ["refresh": .bool(refresh)]),
              let r = try? v.decode(Unpushed.Report.self) else { return }
        report = r
    }

    func card(_ r: Unpushed.Report) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Only on this Mac").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Spacer()
                if scanning { ProgressView().controlSize(.small) }
                recheck
            }
            Text(summary(r)).font(.system(size: 12)).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
            ForEach(r.repos) { repo in repoSection(repo) }
            Text(L(format: "Branches with a commit in the last %lld days, in the folders sessions worked in. A branch already on the remote under any name, or merged with squash, is not listed; nor are the edits of a session still running.", Int64(r.days)))
                .font(.system(size: 11)).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
    }

    func summary(_ r: Unpushed.Report) -> String {
        let branches = r.repos.reduce(0) { $0 + $1.branches.count }
        var parts: [String] = []
        if branches > 0 {
            parts.append(r.commits == 1 ? L("1 commit") : L(format: "%lld commits", Int64(r.commits)))
            if branches > 1 { parts[0] = L(format: "%@ on %lld branches", parts[0], Int64(branches)) }
        }
        if r.files > 0 { parts.append(r.files == 1 ? L("1 edited file left uncommitted") : L(format: "%lld edited files left uncommitted", Int64(r.files))) }
        return parts.joined(separator: " · ") + ". " + L("Not on any remote yet: if this Mac's disk fails, they are lost.")
    }

    func repoSection(_ repo: Unpushed.Repo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(repo.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.text)
                // Only matters for the branches compared with it.
                if let remote = repo.remote, !repo.remoteChecked, !repo.branches.isEmpty {
                    Text(L(format: "%@ did not answer: compared with the branches last fetched", remote))
                        .font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
                } else if repo.remote == nil {
                    Text("no remote").font(.system(size: 11)).foregroundStyle(theme.warn)
                }
                Spacer()
            }
            ForEach(repo.branches, id: \.name) { b in branchRow(b, repo) }
            ForEach(repo.uncommitted, id: \.root) { u in uncommittedRow(u, repo) }
        }
        .padding(.top, 4)
    }

    func branchRow(_ b: Unpushed.Branch, _ repo: Unpushed.Repo) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 10)).foregroundStyle(theme.muted).accessibilityHidden(true)
                    Text(b.name).font(Typo.mono).foregroundStyle(theme.text).lineLimit(1).truncationMode(.middle)
                    Text(stateLabel(b, repo)).font(.system(size: 11)).foregroundStyle(b.state == .diverged ? theme.muted : theme.warn)
                }
                HStack(spacing: 0) {
                    Text("“\(b.subject)” · \(Format.ago(b.lastAt))").lineLimit(1).truncationMode(.tail)
                    if let sid = b.sessions.first, let s = model.session(sid) {
                        Text(" · ")
                        Button(s.title) { open(sid) }.buttonStyle(.plain).foregroundStyle(theme.text).lineLimit(1)
                            .help("Open the session's page")
                    }
                }
                .font(.system(size: 11)).foregroundStyle(theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Moved remote branch: some of these commits may already be on it.
            Text(b.state == .diverged ? (b.commits == 1 ? L("up to 1 commit") : L(format: "up to %lld commits", Int64(b.commits)))
                                      : (b.commits == 1 ? L("1 commit") : L(format: "%lld commits", Int64(b.commits))))
                .font(Typo.numbers).foregroundStyle(theme.text).fixedSize()
            copyButton(command(b, repo), key: repo.root + "|" + b.name)
        }
        .padding(.leading, 12)
    }

    func stateLabel(_ b: Unpushed.Branch, _ repo: Unpushed.Repo) -> String {
        let remote = repo.remote ?? "origin"
        switch b.state {
        case .neverPushed: return L("never pushed")
        case .ahead: return L(format: "ahead of %@/%@", remote, b.name)
        case .diverged: return L(format: "%@/%@ moved since the last fetch", remote, b.name)
        }
    }

    /// Push for a branch that is ahead or new; fetch first when the remote branch moved.
    func command(_ b: Unpushed.Branch, _ repo: Unpushed.Repo) -> String {
        let remote = repo.remote ?? "origin"
        let dir = shellQuoted(repo.root)
        return b.state == .diverged ? "git -C \(dir) fetch \(remote) \(b.name)" : "git -C \(dir) push -u \(remote) \(b.name)"
    }

    func uncommittedRow(_ u: Unpushed.Uncommitted, _ repo: Unpushed.Repo) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.badge.ellipsis").font(.system(size: 10)).foregroundStyle(theme.muted).accessibilityHidden(true)
                    Text(Format.path(u.root) + (u.branch.map { " · " + $0 } ?? "")).font(Typo.mono).foregroundStyle(theme.text)
                        .lineLimit(1).truncationMode(.head).help(u.root)
                    Text("uncommitted").font(.system(size: 11)).foregroundStyle(theme.warn)
                }
                Text(files(u)).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.tail)
                    .help(u.files.joined(separator: "\n"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(u.count == 1 ? L("1 file") : L(format: "%lld files", Int64(u.count))).font(Typo.numbers).foregroundStyle(theme.text).fixedSize()
            Button { NSWorkspace.shared.open(URL(fileURLWithPath: u.root)) } label: { Image(systemName: "folder") }
                .controlSize(.small).help("Show the folder in the Finder").accessibilityLabel("Show the folder in the Finder")
        }
        .padding(.leading, 12)
    }

    func files(_ u: Unpushed.Uncommitted) -> String {
        let shown = u.files.prefix(4).map { ($0 as NSString).lastPathComponent }
        let rest = u.count - shown.count
        return (shown + (rest > 0 ? ["+\(rest)"] : [])).joined(separator: " · ")
    }

    func copyButton(_ cmd: String, key: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
            copied = key
            Task {
                try? await Task.sleep(for: .seconds(2))
                if copied == key { copied = nil }
            }
        } label: {
            Label(copied == key ? L("Copied") : L("Copy command"), systemImage: copied == key ? "checkmark" : "doc.on.doc")
        }
        .controlSize(.small)
        .help(cmd)
    }

    func open(_ sid: String) {
        model.pane = .sessions
        model.scope = .all
        model.filterText = ""
        model.selection = [sid]
        model.detailTab = .card
    }
}
