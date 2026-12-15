import AgtCore
import AgtQuota
import Charts
import GRDB
import SwiftUI

/// Performance view: memory and CPU of Claude Code sessions over time, with the Mac's load.
/// The daemon samples each live session once a minute (`PerfSampler`, 7 days kept); the view reloads
/// its samples every minute while it is shown.
struct PerformanceView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    @AppStorage("perf.range") private var rangeRaw = PerfRange.sixHours.rawValue
    @State private var data = PerfData()
    @State private var loading = true
    @State private var heavy: PerfHeavy?

    var range: PerfRange { PerfRange(rawValue: rangeRaw) ?? .sixHours }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Period longer than the history: say so, otherwise "7 jours" shows a few hours with no explanation.
                if data.partial, !data.samples.isEmpty {
                    Label(L(format: "Measured since %@: the chosen period goes back further than the history.",
                            QuotaText.format(data.domain.lowerBound, "EEE d HH:mm")), systemImage: "clock.arrow.circlepath")
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                }
                // What the app did this week, with an image to share; then what closed sessions left running. Both
                // shown even before the first measurements, when nothing is open.
                WeeklyRecapCard()
                LeftoversCard()
                UnpushedCard()
                if data.samples.isEmpty {
                    EmptyState(symbol: "chart.xyaxis.line", title: loading ? "Reading measurements…" : "No measurements yet",
                               message: "The daemon measures each live session once a minute: the first curves arrive within two minutes.") { EmptyView() }
                        .frame(maxWidth: .infinity).padding(.top, 40)
                } else {
                    tiles
                    memoryChart
                    cpuChart
                    HStack(alignment: .top, spacing: 14) {
                        macMemoryChart.frame(maxWidth: .infinity)
                        loadChart.frame(maxWidth: .infinity)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    if data.system.contains(where: { $0.freePct != nil }) { pressureChart }
                    splitChart
                    if let h = heavy, !h.rows.isEmpty { heavyCard(h) }
                    sessionsTable
                    Label("CPU: share of one core over the minute (100% = one core fully busy). Memory: footprint, as in Activity Monitor; subprocesses = MCP servers, language servers, shells started by the session.",
                          systemImage: "info.circle")
                        .font(.system(size: 11)).foregroundStyle(theme.muted)
                }
            }
            .padding(18)
        }
        .task(id: rangeRaw) {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        // MCP servers: the daemon rereads the processes and counts calls over 30 days (a few seconds):
        // every 5 min is enough, a server's memory barely moves.
        .task {
            while !Task.isCancelled {
                if let r = try? await model.client.call("tools.mcp") { heavy = PerfHeavy(r) }
                try? await Task.sleep(for: .seconds(300))
            }
        }
        // The view title is the window title; the period goes in the toolbar, as in
        // Activity Monitor.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Picker("Period", selection: $rangeRaw) {
                    ForEach(PerfRange.allCases) { r in Text(r.label).tag(r.rawValue) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .help("Chart period")
            }
        }
    }

    func load() async {
        guard let db = model.openDB() else { loading = false; return }
        let r = range
        let titles = Dictionary(model.sessions.map { ($0.id, ($0.title, $0.project)) }, uniquingKeysWith: { a, _ in a })
        let d = await Task.detached { (try? PerfData.load(db, range: r, titles: titles)) ?? PerfData() }.value
        data = d
        loading = false
    }

    // MARK: Current figures

    var tiles: some View {
        HStack(spacing: 10) {
            tile("Session memory", Format.bytes(data.nowMemory), L(format: "%lld sessions measured", data.nowSessions))
            tile("CPU", Self.pct(data.nowCPU), L(format: "peak %@ over the period", Self.pct(data.peakCPU)))
            if let s = data.system.last {
                tile("Mac memory", "\(Format.bytes(Int64(s.memUsed))) / \(Format.bytes(Int64(s.memTotal)))", macMemoryDetail(s))
                tile("Load", QuotaText.number(s.load), L(format: "%lld cores", s.cores))
            }
        }
    }

    func macMemoryDetail(_ s: PerfSystemPoint) -> String {
        let swap = s.swap > 0 ? L(format: "swap %@", Format.bytes(Int64(s.swap))) : L("no swap")
        guard let f = s.freePct else { return swap }
        return L(format: "%lld%% free per macOS · %@", Int64(f.rounded()), swap)
    }

    func tile(_ title: String, _ value: String, _ detail: String) -> some View {
        box {
            VStack(alignment: .leading, spacing: 4) {
                Text(L(title).uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.5).foregroundStyle(theme.muted)
                Text(value).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(theme.text)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(detail).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Courbes

    var palette: [Color] {
        [theme.accent, Color(red: 0.11, green: 0.62, blue: 0.47), Color(red: 0.85, green: 0.37, blue: 0.01),
         Color(red: 0.46, green: 0.44, blue: 0.70), Color(red: 0.91, green: 0.16, blue: 0.54), Color(red: 0.65, green: 0.46, blue: 0.11),
         theme.muted.opacity(0.45)]
    }

    func stacked<Y: View>(_ title: LocalizedStringKey, value: KeyPath<PerfPoint, Double>, height: CGFloat, ticks: [Double],
                          axis: @escaping (Double) -> String, @ViewBuilder caption: () -> Y) -> some View {
        box {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text); Spacer(); caption() }
                Chart(data.points) { p in
                    AreaMark(x: .value("Time", p.at), y: .value("Value", p[keyPath: value]), stacking: .standard)
                        .foregroundStyle(by: .value("Session", p.series))
                        .interpolationMethod(.monotone)
                }
                .chartForegroundStyleScale(domain: data.seriesNames, range: Array(palette.prefix(data.seriesNames.count)))
                .chartLegend(position: .bottom, alignment: .leading, spacing: 8)
                .chartYAxis {
                    AxisMarks(position: .leading, values: ticks) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 5])).foregroundStyle(theme.line)
                        AxisValueLabel { if let n = v.as(Double.self) { Text(axis(n)).foregroundStyle(theme.muted) } }
                    }
                }
                .chartXScale(domain: data.domain)
                .chartXAxis { timeAxis }
                .frame(height: height)
            }
        }
    }

    static let gib = 1_073_741_824.0

    /// Round ticks (1, 2 or 5 × 10ⁿ units) from 0 to above the maximum: without them, Swift Charts ticks
    /// bytes in powers of 10 and shows "4,66 Go".
    static func ticks(_ maxValue: Double, unit: Double, count: Double = 4) -> [Double] {
        guard maxValue > 0 else { return [0] }
        let raw = maxValue / unit / count
        let mag = pow(10, floor(log10(raw)))
        let step = ([1.0, 2, 5, 10].first { $0 * mag >= raw } ?? 10) * mag * unit
        return stride(from: 0, through: maxValue + step * 0.999, by: step).map { $0 }
    }

    var timeAxis: some AxisContent { timeAxis(6) }

    /// Ticks aligned on the hour or the day, based on the span actually shown (not the chosen period: a
    /// 9 h history viewed over "7 jours" is ticked in hours). Each label is unique: the day is
    /// only written on the first tick of each day. The last tick often falls on the right edge: `fixedSize`
    /// keeps its label whole instead of truncating it ("16:…") on half-width charts.
    func timeAxis(_ count: Int) -> some AxisContent {
        let ticks = Self.timeTicks(data.domain, count: count)
        return AxisMarks(values: ticks.map(\.date)) { v in
            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(theme.line.opacity(0.6))
            AxisValueLabel {
                if let d = v.as(Date.self), let t = ticks.first(where: { abs($0.date.timeIntervalSince(d)) < 1 }) {
                    Text(t.label).foregroundStyle(theme.muted).fixedSize()
                }
            }
        }
    }

    /// Smallest step giving at most `count` ticks, aligned on the local calendar (round hours, midnight).
    static func timeTicks(_ domain: ClosedRange<Date>, count: Int, calendar: Calendar = .current) -> [(date: Date, label: String)] {
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        guard span > 0 else { return [] }
        let steps: [TimeInterval] = [300, 600, 900, 1800, 3600, 7200, 10_800, 21_600, 43_200, 86_400, 2 * 86_400]
        let step = steps.first { span / $0 <= Double(max(count, 2)) } ?? 2 * 86_400
        let startOfDay = calendar.startOfDay(for: domain.lowerBound)
        let offset = domain.lowerBound.timeIntervalSince(startOfDay)
        var t = startOfDay.addingTimeInterval((offset / step).rounded(.up) * step)
        var out: [(Date, String)] = []
        var lastDay: Date?
        while t <= domain.upperBound {
            let day = calendar.startOfDay(for: t)
            let label = step >= 86_400 ? QuotaText.format(t, "EEE d")
                : day != lastDay && (lastDay != nil || calendar.startOfDay(for: domain.upperBound) != day) ? QuotaText.format(t, "EEE HH:mm")
                : QuotaText.format(t, "HH:mm")
            out.append((t, label))
            lastDay = day
            // The step does not realign on midnight across a DST change: close enough for an axis.
            t = t.addingTimeInterval(step)
            if step >= 86_400 { t = calendar.startOfDay(for: t.addingTimeInterval(3600)) }
        }
        return out
    }

    var memoryChart: some View {
        stacked("Memory per session", value: \.memory, height: 230, ticks: Self.ticks(data.stackedMax(\.memory), unit: Self.gib), axis: { $0 == 0 ? "0" : Format.bytes(Int64($0)) }) {
            Text("session and subprocesses").font(.system(size: 11)).foregroundStyle(theme.muted)
        }
    }

    var cpuChart: some View {
        stacked("CPU per session", value: \.cpu, height: 190, ticks: Self.ticks(data.stackedMax(\.cpu), unit: 1), axis: { Self.pct($0) }) {
            Text("100% = one core").font(.system(size: 11)).foregroundStyle(theme.muted)
        }
    }

    var macMemoryChart: some View {
        box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Mac memory").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Chart {
                    ForEach(data.system) { s in
                        AreaMark(x: .value("Time", s.at), y: .value("Memory", s.memUsed))
                            .foregroundStyle(theme.accent.opacity(0.25)).interpolationMethod(.monotone)
                        LineMark(x: .value("Time", s.at), y: .value("Memory", s.memUsed), series: .value("Series", "used"))
                            .foregroundStyle(theme.accent).interpolationMethod(.monotone)
                        LineMark(x: .value("Time", s.at), y: .value("Memory", s.claude), series: .value("Series", "claude"))
                            .foregroundStyle(theme.warn).interpolationMethod(.monotone)
                        if s.swap > 0 {
                            LineMark(x: .value("Time", s.at), y: .value("Memory", s.swap), series: .value("Series", "swap"))
                                .foregroundStyle(theme.bad).lineStyle(StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                        }
                    }
                    if let total = data.system.last?.memTotal {
                        RuleMark(y: .value("Total", total)).foregroundStyle(theme.muted).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: Self.ticks(data.system.map { max($0.memTotal, $0.memUsed, $0.swap) }.max() ?? 0, unit: Self.gib)) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 5])).foregroundStyle(theme.line)
                        AxisValueLabel { if let n = v.as(Double.self) { Text(n == 0 ? "0" : Format.bytes(Int64(n))).foregroundStyle(theme.muted) } }
                    }
                }
                .chartXScale(domain: data.domain)
                .chartXAxis { timeAxis(4) }
                .frame(height: 150)
                legend([(theme.accent, "used"), (theme.warn, "Claude Code sessions"), (theme.bad, "swap")])
            }
        }
    }

    var loadChart: some View {
        box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Mac load").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Chart {
                    ForEach(data.system) { s in
                        LineMark(x: .value("Time", s.at), y: .value("Load", s.load)).foregroundStyle(theme.accent).interpolationMethod(.monotone)
                    }
                    if let cores = data.system.last?.cores {
                        RuleMark(y: .value("Cores", cores)).foregroundStyle(theme.warn).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .annotation(position: .top, alignment: .trailing) {
                                Text(L(format: "%lld cores", cores)).font(.system(size: 10)).foregroundStyle(theme.warn)
                            }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 5])).foregroundStyle(theme.line)
                        AxisValueLabel { if let n = v.as(Double.self) { Text(QuotaText.number(n)).foregroundStyle(theme.muted) } }
                    }
                }
                .chartXScale(domain: data.domain)
                .chartXAxis { timeAxis(4) }
                .frame(height: 150)
                legend([(theme.accent, "1-minute load average"), (theme.warn, "above this, processes wait")])
            }
        }
    }

    /// Free memory according to macOS, with the thresholds of the sensitivity chosen for hibernation (gap 93) and
    /// the moments macOS raised an alert: shows when sleeping speeds up, and whether the sensitivity fits.
    var pressureChart: some View {
        box {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Memory pressure").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                    Spacer()
                    Text(L(format: "hibernation responsiveness: %@", L(data.sensitivity.label)))
                        .font(.system(size: 11)).foregroundStyle(theme.muted)
                }
                Chart {
                    // The band of the latest sample stops at the chart edge, not one bucket further.
                    let lastAt = data.system.map(\.at).max() ?? .distantFuture
                    // Tint by the share of the bucket spent in alert: one minute of alert in a one-hour bucket
                    // barely colors anything, a whole hour colors it clearly.
                    ForEach(data.system.filter { $0.alert > 0 }) { s in
                        RectangleMark(xStart: .value("Time", s.at), xEnd: .value("Time", min(lastAt, s.at.addingTimeInterval(Double(data.bucket) / 1000))),
                                      yStart: .value("Free", 0), yEnd: .value("Free", 100))
                            .foregroundStyle(theme.bad.opacity(0.03 + 0.12 * s.alert + 0.15 * s.critical))
                    }
                    ForEach(data.system.filter { $0.freePct != nil }) { s in
                        LineMark(x: .value("Time", s.at), y: .value("Free", s.freePct ?? 0))
                            .foregroundStyle(theme.accent).interpolationMethod(.monotone)
                    }
                    RuleMark(y: .value("Threshold", data.sensitivity.calm)).foregroundStyle(theme.warn).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .top, alignment: .trailing) {
                            Text(L(format: "below %lld%%, sleeping speeds up", Int64(data.sensitivity.calm))).font(.system(size: 10)).foregroundStyle(theme.warn)
                        }
                    RuleMark(y: .value("Threshold", data.sensitivity.full)).foregroundStyle(theme.bad).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .bottom, alignment: .trailing) {
                            Text(L(format: "below %lld%%, full pressure", Int64(data.sensitivity.full))).font(.system(size: 10)).foregroundStyle(theme.bad)
                        }
                }
                .chartYScale(domain: 0...100)
                // Same period as the other charts, even when free memory has only been measured recently.
                .chartXScale(domain: data.domain)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 5])).foregroundStyle(theme.line)
                        AxisValueLabel { if let n = v.as(Double.self) { Text(QuotaText.percent(n)).foregroundStyle(theme.muted) } }
                    }
                }
                .chartXAxis { timeAxis }
                .frame(height: 150)
                legend([(theme.accent, "free memory per macOS"), (theme.bad, "macOS alert, darker the longer it lasts")])
            }
        }
    }

    /// "2,1 Go · 1 copie · 79 appels en 30 j": singular agreement where needed.
    func annotation(_ r: PerfHeavy.Row) -> String {
        var parts = [Format.bytes(r.bytes), r.copies == 1 ? L("1 copy") : L(format: "%lld copies", Int64(r.copies))]
        if r.kind == .undeclared { parts.append(L("no longer declared")) }
        if r.kind == .used || r.kind == .idle {
            parts.append(r.calls == 1 ? L("1 call in 30 days") : L(format: "%lld calls in 30 days", Int64(r.calls)))
        }
        return parts.joined(separator: " · ")
    }

    /// What MCP servers and other subprocesses of open sessions weigh, and the ones that go unused.
    /// Same computation as the "Poids des sessions ouvertes" card in Tools, placed where you look at memory.
    func heavyCard(_ h: PerfHeavy) -> some View {
        let color: (PerfHeavy.Kind) -> Color = { switch $0 { case .used: theme.accent; case .idle: theme.warn; case .undeclared: theme.bad; case .other: theme.muted } }
        return box {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("MCP servers and other subprocesses").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                    Spacer()
                    Button("See in Tools") { model.pane = .tools }.buttonStyle(.link).font(.system(size: 11))
                }
                Text(L(format: "%@ for %lld copies of MCP servers: each session starts its own.", Format.bytes(h.mcpBytes), Int64(h.mcpCopies)))
                    .font(.system(size: 12)).foregroundStyle(theme.text)
                if h.idleBytes > 0 {
                    Text(L(format: "%@ goes to servers called at most once in 30 days: %@. Removing them from the profiles' configuration frees this memory the next time each session starts.",
                           Format.bytes(h.idleBytes), h.idleNames.joined(separator: ", ")))
                        .font(.system(size: 12)).foregroundStyle(theme.warn).fixedSize(horizontal: false, vertical: true)
                }
                if h.undeclaredBytes > 0 {
                    Text(L(format: "%@ goes to MCP servers that are no longer declared: sessions opened before their removal still run them. The memory comes back when those sessions sleep or close.",
                           Format.bytes(h.undeclaredBytes)))
                        .font(.system(size: 12)).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true)
                    let targets = model.sessions.filter { $0.state.isLive && h.undeclaredSessions.contains($0.id) }
                    if !targets.isEmpty {
                        Button(targets.count == 1 ? L("Put this session to sleep") : L(format: "Put these %lld sessions to sleep", targets.count)) {
                            model.sleep(targets)
                        }
                        .help(L("They wake up where they left off, without the removed servers. The undo banner wakes them right away."))
                    }
                }
                Chart(h.rows) { r in
                    BarMark(x: .value("Memory", Double(r.bytes)), y: .value("Processes", r.name))
                        .foregroundStyle(color(r.kind))
                        .annotation(position: .trailing, alignment: .leading) {
                            Text(annotation(r))
                                .font(.system(size: 10)).foregroundStyle(theme.muted)
                        }
                }
                .chartXScale(domain: 0...Double(h.rows.map(\.bytes).max() ?? 1) * 1.45)
                .chartXAxis(.hidden)
                .chartYAxis { AxisMarks { _ in AxisValueLabel().foregroundStyle(theme.text) } }
                .frame(height: CGFloat(h.rows.count) * 24 + 10)
                legend([(theme.accent, "MCP server in use"), (theme.warn, "called at most once in 30 days"),
                        (theme.bad, "no longer declared"), (theme.muted, "other subprocess")])
            }
        }
    }

    func legend(_ items: [(Color, String)]) -> some View {
        HStack(spacing: 12) {
            ForEach(items, id: \.1) { c, t in
                HStack(spacing: 4) { Circle().fill(c).frame(width: 7, height: 7); Text(L(t)) }
            }
        }
        .font(.system(size: 11)).foregroundStyle(theme.muted)
    }

    /// Average memory of each session over the period, its own plus its subprocesses'.
    var splitChart: some View {
        let top = Array(data.stats.prefix(10))
        return box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Where the memory goes").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Chart {
                    ForEach(top) { s in
                        BarMark(x: .value("Memory", s.ownMemory), y: .value("Session", s.label))
                            .foregroundStyle(by: .value("Share", L("session")))
                        BarMark(x: .value("Memory", s.childrenMemory), y: .value("Session", s.label))
                            .foregroundStyle(by: .value("Share", L("subprocesses")))
                    }
                }
                .chartForegroundStyleScale(domain: [L("session"), L("subprocesses")], range: [theme.accent, theme.warn])
                .chartLegend(position: .bottom, alignment: .leading)
                .chartXAxis {
                    AxisMarks(values: Self.ticks(top.map { $0.ownMemory + $0.childrenMemory }.max() ?? 0, unit: Self.gib)) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 5])).foregroundStyle(theme.line)
                        AxisValueLabel { if let n = v.as(Double.self) { Text(n == 0 ? "0" : Format.bytes(Int64(n))).foregroundStyle(theme.muted) } }
                    }
                }
                .chartYAxis { AxisMarks { _ in AxisValueLabel().foregroundStyle(theme.text) } }
                .frame(height: CGFloat(max(3, top.count)) * 26 + 40)
            }
        }
    }

    // MARK: Tableau

    var sessionsTable: some View {
        box {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sessions over the period").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                HStack {
                    Text("Session").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Memory").frame(width: 120, alignment: .leading)
                    Text("Avg.").frame(width: 70, alignment: .trailing)
                    Text("Peak").frame(width: 70, alignment: .trailing)
                    Text("Avg. CPU").frame(width: 70, alignment: .trailing)
                    Text("CPU time").frame(width: 80, alignment: .trailing)
                    Text("Subproc.").frame(width: 70, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.muted)
                ForEach(data.stats) { s in
                    Button { open(s.sessionID) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(s.title).foregroundStyle(theme.text).lineLimit(1)
                                if let p = s.project { Text(p).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            spark(s.sessionID).frame(width: 120, height: 22)
                            Text(Format.bytes(Int64(s.avgMemory))).frame(width: 70, alignment: .trailing)
                            Text(Format.bytes(Int64(s.peakMemory))).frame(width: 70, alignment: .trailing)
                            Text(Self.pct(s.avgCPU)).frame(width: 70, alignment: .trailing)
                            Text(Self.duration(s.cpuSeconds)).frame(width: 80, alignment: .trailing)
                            Text("\(s.children)").frame(width: 70, alignment: .trailing)
                        }
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(theme.text)
                        .padding(.vertical, 3).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open the session's page")
                    Divider().overlay(theme.line)
                }
            }
        }
    }

    /// Session memory trend: the scale starts from its minimum, with a margin, so that a
    /// variation of a few percent shows and a stable memory stays a line in the middle.
    func spark(_ id: String) -> some View {
        let pts = data.sparks[id] ?? []
        let lo = pts.map(\.memory).min() ?? 0, hi = pts.map(\.memory).max() ?? 1
        let pad = max((hi - lo) * 0.15, hi * 0.02, 1)
        return Chart(pts) { p in
            LineMark(x: .value("Time", p.at), y: .value("Memory", p.memory)).foregroundStyle(theme.accent)
                .lineStyle(StrokeStyle(lineWidth: 1.4)).interpolationMethod(.monotone)
        }
        .chartXScale(domain: data.domain)
        .chartYScale(domain: (lo - pad)...(hi + pad))
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .accessibilityHidden(true)
    }

    func open(_ sid: String) {
        model.pane = .sessions
        model.scope = .all
        model.filterText = ""
        model.selection = [sid]
        model.detailTab = .card
    }

    func box<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        c()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
    }

    static func pct(_ v: Double) -> String { QuotaText.percent(v >= 10 ? v.rounded() : (v * 10).rounded() / 10) }

    static func duration(_ s: Double) -> String {
        s < 60 ? L(format: "%lld s", Int(s.rounded())) : QuotaText.duration(s)
    }
}

enum PerfRange: String, CaseIterable, Identifiable {
    case hour, sixHours, day, week
    var id: String { rawValue }
    var label: String {
        switch self { case .hour: L("1 h"); case .sixHours: L("6 h"); case .day: L("24 h"); case .week: L("7 days") }
    }
    var ms: Int64 {
        switch self { case .hour: 3_600_000; case .sixHours: 6 * 3_600_000; case .day: 86_400_000; case .week: 7 * 86_400_000 }
    }
}

struct PerfPoint: Identifiable {
    var at: Date; var series: String; var memory: Double; var cpu: Double
    var id: String { "\(at.timeIntervalSince1970)-\(series)" }
}

struct PerfSystemPoint: Identifiable {
    var at: Date; var load: Double; var memUsed: Double; var memTotal: Double; var swap: Double; var cores: Int; var claude: Double
    /// Free memory according to macOS (lowest in the interval), and share of the interval spent in a macOS alert
    /// (warning or above) and in a critical alert, from 0 to 1.
    var freePct: Double? = nil; var alert: Double = 0; var critical: Double = 0
    var id: Double { at.timeIntervalSince1970 }
}

struct PerfSessionStat: Identifiable {
    var sessionID: String; var title: String; var project: String?
    var avgMemory: Double; var peakMemory: Double; var ownMemory: Double; var childrenMemory: Double
    var avgCPU: Double; var cpuSeconds: Double; var children: Int
    var id: String { sessionID }
    /// Short, unique label for the bar axis.
    var label: String { String(title.prefix(34)) + " · " + sessionID.prefix(4) }
}

struct PerfData {
    /// Maximum height of a stacked curve: the sum of the series at the same instant.
    func stackedMax(_ value: KeyPath<PerfPoint, Double>) -> Double {
        Dictionary(grouping: points, by: \.at).values.map { $0.reduce(0) { $0 + $1[keyPath: value] } }.max() ?? 0
    }

    var samples: [PerfPoint] = []
    var points: [PerfPoint] = []
    var seriesNames: [String] = []
    var system: [PerfSystemPoint] = []
    var stats: [PerfSessionStat] = []
    var sparks: [String: [PerfPoint]] = [:]
    var domain: ClosedRange<Date> = Date()...Date()
    var nowMemory: Int64 = 0
    var nowCPU: Double = 0
    var peakCPU: Double = 0
    var nowSessions = 0
    var bucket: Int64 = 60_000
    /// The history starts after the beginning of the chosen period (first days of use, rebuilt database).
    var partial = false
    var sensitivity = PerfSensitivity.normal

    static let topSeries = 6

    static func load(_ db: DatabaseQueue, range: PerfRange, titles: [String: (String, String?)]) throws -> PerfData {
        let now = nowMs()
        let since = now - range.ms
        var d = PerfData()
        try db.read { db in
            // Buckets and axis follow what is measured: 9 h of history over "7 jours" read in 3 min buckets,
            // not 56. At most ~180 points per curve, one minute at least.
            let first = try Int64.fetchOne(db, sql: """
                SELECT min(m) FROM (SELECT min(at) AS m FROM perf_samples WHERE at >= ?1 UNION ALL SELECT min(at) FROM perf_system WHERE at >= ?1)
                """, arguments: [since])
            let start = max(since, first ?? since)
            let bucket = max(Int64(60_000), ((now - start) / 180) / 60_000 * 60_000)
            d.bucket = bucket
            d.partial = start - since > bucket
            d.domain = Date(ms: start / bucket * bucket)...Date(ms: now)
            let rows = try Row.fetchAll(db, sql: """
                SELECT (at / ?1) * ?1 AS b, session_id,
                  avg(coalesce(rss_bytes,0) + coalesce(children_rss_bytes,0)) AS mem,
                  avg(coalesce(cpu_pct,0) + coalesce(children_cpu_pct,0)) AS cpu
                FROM perf_samples WHERE at >= ?2 GROUP BY b, session_id ORDER BY b
                """, arguments: [d.bucket, since])
            let stats = try Row.fetchAll(db, sql: """
                SELECT session_id,
                  avg(coalesce(rss_bytes,0) + coalesce(children_rss_bytes,0)) AS mem,
                  max(coalesce(rss_bytes,0) + coalesce(children_rss_bytes,0)) AS peak,
                  avg(coalesce(rss_bytes,0)) AS own, avg(coalesce(children_rss_bytes,0)) AS kids,
                  avg(coalesce(cpu_pct,0) + coalesce(children_cpu_pct,0)) AS cpu,
                  sum(coalesce(cpu_pct,0) + coalesce(children_cpu_pct,0)) * 0.6 AS cpu_s,
                  max(coalesce(children,0)) AS n
                FROM perf_samples WHERE at >= ? GROUP BY session_id ORDER BY mem DESC
                """, arguments: [since])
            let sys = try Row.fetchAll(db, sql: """
                SELECT (at / ?1) * ?1 AS b, avg(load1) AS load, avg(mem_used) AS used, max(mem_total) AS total,
                  avg(swap_used) AS swap, max(cpu_count) AS cores, min(free_pct) AS free,
                  avg(CASE WHEN pressure_level >= 2 THEN 1.0 ELSE 0.0 END) AS alert,
                  avg(CASE WHEN pressure_level >= 4 THEN 1.0 ELSE 0.0 END) AS critical
                FROM perf_system WHERE at >= ?2 GROUP BY b ORDER BY b
                """, arguments: [d.bucket, since])
            let last = try Int64.fetchOne(db, sql: "SELECT max(at) FROM perf_samples")
            let latest = try last.map { try Row.fetchAll(db, sql: """
                SELECT coalesce(rss_bytes,0) + coalesce(children_rss_bytes,0) AS mem, coalesce(cpu_pct,0) + coalesce(children_cpu_pct,0) AS cpu
                FROM perf_samples WHERE at = ?
                """, arguments: [$0]) } ?? []
            d.build(rows: rows, stats: stats, sys: sys, latest: latest, titles: titles)
            d.sensitivity = .from(try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key='hibernation.sensitivity'"))
        }
        return d
    }

    mutating func build(rows: [Row], stats: [Row], sys: [Row], latest: [Row], titles: [String: (String, String?)]) {
        self.stats = stats.map { r in
            let id: String = r["session_id"]
            let t = titles[id]
            return PerfSessionStat(sessionID: id, title: t?.0 ?? String(id.prefix(8)), project: t?.1.map { ($0 as NSString).lastPathComponent },
                                   avgMemory: r["mem"] ?? 0, peakMemory: r["peak"] ?? 0, ownMemory: r["own"] ?? 0, childrenMemory: r["kids"] ?? 0,
                                   avgCPU: r["cpu"] ?? 0, cpuSeconds: r["cpu_s"] ?? 0, children: r["n"] ?? 0)
        }
        // The six heaviest sessions on average get their own color; the others are grouped.
        let top = Array(self.stats.prefix(Self.topSeries))
        let name = Dictionary(top.map { ($0.sessionID, $0.label) }, uniquingKeysWith: { a, _ in a })
        let others = L("Others")
        var byBucket: [Int64: [String: (Double, Double)]] = [:]
        var claude: [Int64: Double] = [:]
        for r in rows {
            let b: Int64 = r["b"], id: String = r["session_id"]
            let mem: Double = r["mem"] ?? 0, cpu: Double = r["cpu"] ?? 0
            let key = name[id] ?? others
            var cur = byBucket[b, default: [:]][key] ?? (0, 0)
            cur.0 += mem; cur.1 += cpu
            byBucket[b, default: [:]][key] = cur
            claude[b, default: 0] += mem
            let p = PerfPoint(at: Date(ms: b), series: id, memory: mem, cpu: cpu)
            sparks[id, default: []].append(p)
            samples.append(p)
        }
        let hasOthers = self.stats.count > Self.topSeries
        seriesNames = top.map(\.label) + (hasOthers ? [others] : [])
        // Each series has a value at every instant (zero when the session was not running), for clean stacking.
        for b in byBucket.keys.sorted() {
            let m = byBucket[b] ?? [:]
            for s in seriesNames {
                let v = m[s] ?? (0, 0)
                points.append(PerfPoint(at: Date(ms: b), series: s, memory: v.0, cpu: v.1))
            }
        }
        peakCPU = byBucket.values.map { $0.values.reduce(0) { $0 + $1.1 } }.max() ?? 0
        system = sys.map { r in
            let b: Int64 = r["b"]
            return PerfSystemPoint(at: Date(ms: b), load: r["load"] ?? 0, memUsed: r["used"] ?? 0, memTotal: r["total"] ?? 0,
                                   swap: r["swap"] ?? 0, cores: r["cores"] ?? 0, claude: claude[b] ?? 0,
                                   freePct: r["free"], alert: r["alert"] ?? 0, critical: r["critical"] ?? 0)
        }
        nowSessions = latest.count
        nowMemory = Int64(latest.reduce(0.0) { $0 + ($1["mem"] as Double? ?? 0) })
        nowCPU = latest.reduce(0.0) { $0 + ($1["cpu"] as Double? ?? 0) }
    }
}

/// Hibernation sensitivity thresholds (`MemoryPressure.Sensitivity` on the daemon side), read from the settings.
struct PerfSensitivity {
    var label: String; var calm: Double; var full: Double
    static let normal = PerfSensitivity(label: "Normal", calm: 50, full: 15)
    static func from(_ raw: String?) -> PerfSensitivity {
        switch raw?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "gentle": PerfSensitivity(label: "Gentle", calm: 35, full: 10)
        case "strong": PerfSensitivity(label: "Strong", calm: 65, full: 25)
        default: .normal
        }
    }
}

/// MCP servers and other subprocesses of open sessions (`tools.mcp`), for the Performance view.
struct PerfHeavy {
    enum Kind { case used, idle, undeclared, other }
    struct Row: Identifiable { var name: String; var bytes: Int64; var copies: Int; var calls: Int; var kind: Kind; var id: String { name } }
    var rows: [Row] = []
    var mcpBytes: Int64 = 0
    var mcpCopies = 0
    var idleBytes: Int64 = 0
    var idleNames: [String] = []
    var undeclaredBytes: Int64 = 0
    /// Sessions running these servers: putting them to sleep then waking them restarts them without the servers.
    var undeclaredSessions: [String] = []

    init(_ r: JSONValue) {
        let w = r["weight"]
        mcpBytes = w?["mcp_bytes"]?.intValue ?? 0
        mcpCopies = Int(w?["mcp_copies"]?.intValue ?? 0)
        idleBytes = w?["idle_mcp_bytes"]?.intValue ?? 0
        idleNames = w?["idle_mcp"]?.stringArray ?? []
        undeclaredBytes = w?["undeclared_mcp_bytes"]?.intValue ?? 0
        undeclaredSessions = w?["undeclared_sessions"]?.stringArray ?? []
        // A server declared in several profiles or repos comes back once per declaration, with the same processes:
        // keep the largest measurement per name, and the most calls.
        var byName: [String: Row] = [:]
        for s in r["servers"]?.arrayValue ?? [] {
            let name = s["name"]?.stringValue ?? "?"
            let bytes = s["memoryBytes"]?.intValue ?? 0
            guard bytes > 0 else { continue }
            var row = byName[name] ?? Row(name: name, bytes: 0, copies: 0, calls: 0, kind: .used)
            row.bytes = max(row.bytes, bytes)
            row.copies = max(row.copies, Int(s["copies"]?.intValue ?? 0))
            row.calls = max(row.calls, Int(s["calls30d"]?.intValue ?? 0))
            row.kind = idleNames.contains(name) ? .idle : .used
            byName[name] = row
        }
        let others = (w?["others"]?.arrayValue ?? []).compactMap { o -> Row? in
            let b = o["bytes"]?.intValue ?? 0
            return b >= 50_000_000 ? Row(name: o["label"]?.stringValue ?? "?", bytes: b, copies: Int(o["copies"]?.intValue ?? 0), calls: 0,
                                kind: o["mcp"]?.boolValue == true ? .undeclared : .other) : nil
        }
        rows = Array((Array(byName.values) + others).sorted { $0.bytes > $1.bytes }.prefix(10))
    }
}
