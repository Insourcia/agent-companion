import AgtCore
import AgtQuota
import Charts
import GRDB
import SwiftUI

/// Vue Performance : mémoire et CPU des sessions Claude Code au fil du temps, avec la charge du Mac.
/// Le démon mesure chaque session vivante une fois par minute (`PerfSampler`, 7 jours gardés) ; la vue relit
/// ses mesures toutes les minutes tant qu'elle est affichée.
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
                // Période plus longue que l'historique : le dire, sinon « 7 jours » montre quelques heures sans explication.
                if data.partial, !data.samples.isEmpty {
                    Label(L(format: "Mesuré depuis %@ : la période choisie remonte plus loin que l'historique.",
                            QuotaText.format(data.domain.lowerBound, "EEE d HH:mm")), systemImage: "clock.arrow.circlepath")
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                }
                if data.samples.isEmpty {
                    EmptyState(symbol: "chart.xyaxis.line", title: loading ? "Lecture des mesures…" : "Pas encore de mesure",
                               message: "Le démon mesure chaque session vivante une fois par minute : les premières courbes arrivent dans deux minutes.") { EmptyView() }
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
                    Label("CPU : part d'un cœur sur la minute (100 % = un cœur occupé en continu). Mémoire : empreinte, comme le Moniteur d'activité ; sous-processus = serveurs MCP, serveurs de langage, shells lancés par la session.",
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
        // Serveurs MCP : le démon relit les processus et compte les appels sur 30 jours (quelques secondes) :
        // toutes les 5 min suffisent, la mémoire d'un serveur bouge peu.
        .task {
            while !Task.isCancelled {
                if let r = try? await model.client.call("tools.mcp") { heavy = PerfHeavy(r) }
                try? await Task.sleep(for: .seconds(300))
            }
        }
        // Le titre de la vue est celui de la fenêtre ; la période va dans la barre d'outils, comme dans le
        // Moniteur d'activité.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Picker("Période", selection: $rangeRaw) {
                    ForEach(PerfRange.allCases) { r in Text(r.label).tag(r.rawValue) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .help("Période des graphiques")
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

    // MARK: Chiffres du moment

    var tiles: some View {
        HStack(spacing: 10) {
            tile("Mémoire des sessions", Format.bytes(data.nowMemory), L(format: "%lld sessions mesurées", data.nowSessions))
            tile("Processeur", Self.pct(data.nowCPU), L(format: "pic %@ sur la période", Self.pct(data.peakCPU)))
            if let s = data.system.last {
                tile("Mémoire du Mac", "\(Format.bytes(Int64(s.memUsed))) / \(Format.bytes(Int64(s.memTotal)))", macMemoryDetail(s))
                tile("Charge", QuotaText.number(s.load), L(format: "%lld cœurs", s.cores))
            }
        }
    }

    func macMemoryDetail(_ s: PerfSystemPoint) -> String {
        let swap = s.swap > 0 ? L(format: "swap %@", Format.bytes(Int64(s.swap))) : L("pas de swap")
        guard let f = s.freePct else { return swap }
        return L(format: "%lld %% libre selon macOS · %@", Int64(f.rounded()), swap)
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
                    AreaMark(x: .value("Heure", p.at), y: .value("Valeur", p[keyPath: value]), stacking: .standard)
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

    /// Graduations rondes (1, 2 ou 5 × 10ⁿ unités) de 0 au-dessus du maximum : sans elles, Swift Charts gradue
    /// les octets en puissances de 10 et affiche « 4,66 Go ».
    static func ticks(_ maxValue: Double, unit: Double, count: Double = 4) -> [Double] {
        guard maxValue > 0 else { return [0] }
        let raw = maxValue / unit / count
        let mag = pow(10, floor(log10(raw)))
        let step = ([1.0, 2, 5, 10].first { $0 * mag >= raw } ?? 10) * mag * unit
        return stride(from: 0, through: maxValue + step * 0.999, by: step).map { $0 }
    }

    var timeAxis: some AxisContent { timeAxis(6) }

    /// Repères calés sur l'heure ou le jour, d'après la durée vraiment montrée (pas la période choisie : un
    /// historique de 9 h vu sur « 7 jours » se gradue en heures). Chaque étiquette est unique : le jour n'est
    /// écrit qu'au premier repère de chaque journée. Le dernier repère tombe souvent au bord droit : `fixedSize`
    /// garde son étiquette entière au lieu de la tronquer (« 16:… ») sur les graphiques en demi-largeur.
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

    /// Pas le plus petit qui donne au plus `count` repères, aligné sur le calendrier local (heures rondes, minuit).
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
            // Le pas ne se recale pas sur minuit au changement d'heure : assez juste pour un axe.
            t = t.addingTimeInterval(step)
            if step >= 86_400 { t = calendar.startOfDay(for: t.addingTimeInterval(3600)) }
        }
        return out
    }

    var memoryChart: some View {
        stacked("Mémoire par session", value: \.memory, height: 230, ticks: Self.ticks(data.stackedMax(\.memory), unit: Self.gib), axis: { $0 == 0 ? "0" : Format.bytes(Int64($0)) }) {
            Text("session et sous-processus").font(.system(size: 11)).foregroundStyle(theme.muted)
        }
    }

    var cpuChart: some View {
        stacked("Processeur par session", value: \.cpu, height: 190, ticks: Self.ticks(data.stackedMax(\.cpu), unit: 1), axis: { Self.pct($0) }) {
            Text("100 % = un cœur").font(.system(size: 11)).foregroundStyle(theme.muted)
        }
    }

    var macMemoryChart: some View {
        box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Mémoire du Mac").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Chart {
                    ForEach(data.system) { s in
                        AreaMark(x: .value("Heure", s.at), y: .value("Mémoire", s.memUsed))
                            .foregroundStyle(theme.accent.opacity(0.25)).interpolationMethod(.monotone)
                        LineMark(x: .value("Heure", s.at), y: .value("Mémoire", s.memUsed), series: .value("Courbe", "utilisée"))
                            .foregroundStyle(theme.accent).interpolationMethod(.monotone)
                        LineMark(x: .value("Heure", s.at), y: .value("Mémoire", s.claude), series: .value("Courbe", "claude"))
                            .foregroundStyle(theme.warn).interpolationMethod(.monotone)
                        if s.swap > 0 {
                            LineMark(x: .value("Heure", s.at), y: .value("Mémoire", s.swap), series: .value("Courbe", "swap"))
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
                legend([(theme.accent, "utilisée"), (theme.warn, "sessions Claude Code"), (theme.bad, "swap")])
            }
        }
    }

    var loadChart: some View {
        box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Charge du Mac").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Chart {
                    ForEach(data.system) { s in
                        LineMark(x: .value("Heure", s.at), y: .value("Charge", s.load)).foregroundStyle(theme.accent).interpolationMethod(.monotone)
                    }
                    if let cores = data.system.last?.cores {
                        RuleMark(y: .value("Cœurs", cores)).foregroundStyle(theme.warn).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .annotation(position: .top, alignment: .trailing) {
                                Text(L(format: "%lld cœurs", cores)).font(.system(size: 10)).foregroundStyle(theme.warn)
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
                legend([(theme.accent, "charge moyenne sur 1 min"), (theme.warn, "au-delà, des processus attendent")])
            }
        }
    }

    /// Mémoire libre selon macOS, avec les seuils de la réactivité choisie pour l'hibernation (écart 93) et les
    /// moments où macOS a signalé une alerte : on voit quand la veille s'accélère, et si la réactivité convient.
    var pressureChart: some View {
        box {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Pression mémoire").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                    Spacer()
                    Text(L(format: "réactivité de l'hibernation : %@", L(data.sensitivity.label)))
                        .font(.system(size: 11)).foregroundStyle(theme.muted)
                }
                Chart {
                    // La bande du dernier relevé s'arrête au bord du graphique, pas une tranche plus loin.
                    let lastAt = data.system.map(\.at).max() ?? .distantFuture
                    // Teinte selon la part de la tranche passée en alerte : une minute d'alerte dans une tranche d'une
                    // heure ne colore presque rien, une heure entière colore franchement.
                    ForEach(data.system.filter { $0.alert > 0 }) { s in
                        RectangleMark(xStart: .value("Heure", s.at), xEnd: .value("Heure", min(lastAt, s.at.addingTimeInterval(Double(data.bucket) / 1000))),
                                      yStart: .value("Libre", 0), yEnd: .value("Libre", 100))
                            .foregroundStyle(theme.bad.opacity(0.03 + 0.12 * s.alert + 0.15 * s.critical))
                    }
                    ForEach(data.system.filter { $0.freePct != nil }) { s in
                        LineMark(x: .value("Heure", s.at), y: .value("Libre", s.freePct ?? 0))
                            .foregroundStyle(theme.accent).interpolationMethod(.monotone)
                    }
                    RuleMark(y: .value("Seuil", data.sensitivity.calm)).foregroundStyle(theme.warn).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .top, alignment: .trailing) {
                            Text(L(format: "sous %lld %%, la veille s'accélère", Int64(data.sensitivity.calm))).font(.system(size: 10)).foregroundStyle(theme.warn)
                        }
                    RuleMark(y: .value("Seuil", data.sensitivity.full)).foregroundStyle(theme.bad).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .bottom, alignment: .trailing) {
                            Text(L(format: "sous %lld %%, pression pleine", Int64(data.sensitivity.full))).font(.system(size: 10)).foregroundStyle(theme.bad)
                        }
                }
                .chartYScale(domain: 0...100)
                // Même période que les autres graphiques, même quand la mémoire libre n'est mesurée que depuis peu.
                .chartXScale(domain: data.domain)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 5])).foregroundStyle(theme.line)
                        AxisValueLabel { if let n = v.as(Double.self) { Text(QuotaText.percent(n)).foregroundStyle(theme.muted) } }
                    }
                }
                .chartXAxis { timeAxis }
                .frame(height: 150)
                legend([(theme.accent, "mémoire libre selon macOS"), (theme.bad, "alerte de macOS, plus foncée quand elle dure")])
            }
        }
    }

    /// « 2,1 Go · 1 copie · 79 appels en 30 j » : accords au singulier quand il le faut.
    func annotation(_ r: PerfHeavy.Row) -> String {
        var parts = [Format.bytes(r.bytes), r.copies == 1 ? L("1 copie") : L(format: "%lld copies", Int64(r.copies))]
        if r.kind == .undeclared { parts.append(L("plus déclaré")) }
        if r.kind == .used || r.kind == .idle {
            parts.append(r.calls == 1 ? L("1 appel en 30 j") : L(format: "%lld appels en 30 j", Int64(r.calls)))
        }
        return parts.joined(separator: " · ")
    }

    /// Ce que pèsent les serveurs MCP et les autres sous-processus des sessions ouvertes, et ceux qui ne servent pas.
    /// Le même calcul que la carte « Poids des sessions ouvertes » d'Outils, mis là où on regarde la mémoire.
    func heavyCard(_ h: PerfHeavy) -> some View {
        let color: (PerfHeavy.Kind) -> Color = { switch $0 { case .used: theme.accent; case .idle: theme.warn; case .undeclared: theme.bad; case .other: theme.muted } }
        return box {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Serveurs MCP et autres sous-processus").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                    Spacer()
                    Button("Voir dans Outils") { model.pane = .outils }.buttonStyle(.link).font(.system(size: 11))
                }
                Text(L(format: "%@ pour %lld copies de serveurs MCP : chaque session lance les siennes.", Format.bytes(h.mcpBytes), Int64(h.mcpCopies)))
                    .font(.system(size: 12)).foregroundStyle(theme.text)
                if h.idleBytes > 0 {
                    Text(L(format: "%@ vont à des serveurs appelés au plus une fois en 30 jours : %@. Les retirer de la configuration des profils libère cette mémoire au prochain démarrage de chaque session.",
                           Format.bytes(h.idleBytes), h.idleNames.joined(separator: ", ")))
                        .font(.system(size: 12)).foregroundStyle(theme.warn).fixedSize(horizontal: false, vertical: true)
                }
                if h.undeclaredBytes > 0 {
                    Text(L(format: "%@ vont à des serveurs MCP qui ne sont plus déclarés : des sessions ouvertes avant leur retrait les font encore tourner. La mémoire revient quand ces sessions s'endorment ou se ferment.",
                           Format.bytes(h.undeclaredBytes)))
                        .font(.system(size: 12)).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true)
                    let targets = model.sessions.filter { $0.state.isLive && h.undeclaredSessions.contains($0.id) }
                    if !targets.isEmpty {
                        Button(targets.count == 1 ? L("Endormir cette session") : L(format: "Endormir ces %lld sessions", targets.count)) {
                            model.sleep(targets)
                        }
                        .help(L("Elles se réveillent au même point, sans les serveurs retirés. Le bandeau d'annulation les réveille tout de suite."))
                    }
                }
                Chart(h.rows) { r in
                    BarMark(x: .value("Mémoire", Double(r.bytes)), y: .value("Processus", r.name))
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
                legend([(theme.accent, "serveur MCP utilisé"), (theme.warn, "appelé au plus une fois en 30 jours"),
                        (theme.bad, "plus déclaré"), (theme.muted, "autre sous-processus")])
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

    /// Mémoire moyenne de chaque session sur la période, la sienne et celle de ses sous-processus.
    var splitChart: some View {
        let top = Array(data.stats.prefix(10))
        return box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Où va la mémoire").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Chart {
                    ForEach(top) { s in
                        BarMark(x: .value("Mémoire", s.ownMemory), y: .value("Session", s.label))
                            .foregroundStyle(by: .value("Part", L("session")))
                        BarMark(x: .value("Mémoire", s.childrenMemory), y: .value("Session", s.label))
                            .foregroundStyle(by: .value("Part", L("sous-processus")))
                    }
                }
                .chartForegroundStyleScale(domain: [L("session"), L("sous-processus")], range: [theme.accent, theme.warn])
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
                Text("Sessions sur la période").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                HStack {
                    Text("Session").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Mémoire").frame(width: 120, alignment: .leading)
                    Text("Moy.").frame(width: 70, alignment: .trailing)
                    Text("Pic").frame(width: 70, alignment: .trailing)
                    Text("CPU moy.").frame(width: 70, alignment: .trailing)
                    Text("Temps CPU").frame(width: 80, alignment: .trailing)
                    Text("Sous-proc.").frame(width: 70, alignment: .trailing)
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
                    .help("Ouvrir la fiche de la session")
                    Divider().overlay(theme.line)
                }
            }
        }
    }

    /// Tendance de la mémoire de la session : l'échelle part de son minimum, avec une marge, pour qu'une
    /// variation de quelques pour cent se voie et qu'une mémoire stable reste une ligne au milieu.
    func spark(_ id: String) -> some View {
        let pts = data.sparks[id] ?? []
        let lo = pts.map(\.memory).min() ?? 0, hi = pts.map(\.memory).max() ?? 1
        let pad = max((hi - lo) * 0.15, hi * 0.02, 1)
        return Chart(pts) { p in
            LineMark(x: .value("Heure", p.at), y: .value("Mémoire", p.memory)).foregroundStyle(theme.accent)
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
        model.detailTab = .fiche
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
        switch self { case .hour: L("1 h"); case .sixHours: L("6 h"); case .day: L("24 h"); case .week: L("7 jours") }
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
    /// Mémoire libre selon macOS (le plus bas de l'intervalle), et part de l'intervalle passée en alerte de macOS
    /// (avertissement ou plus) et en alerte critique, de 0 à 1.
    var freePct: Double? = nil; var alert: Double = 0; var critical: Double = 0
    var id: Double { at.timeIntervalSince1970 }
}

struct PerfSessionStat: Identifiable {
    var sessionID: String; var title: String; var project: String?
    var avgMemory: Double; var peakMemory: Double; var ownMemory: Double; var childrenMemory: Double
    var avgCPU: Double; var cpuSeconds: Double; var children: Int
    var id: String { sessionID }
    /// Étiquette courte et unique pour l'axe des barres.
    var label: String { String(title.prefix(34)) + " · " + sessionID.prefix(4) }
}

struct PerfData {
    /// Hauteur maximale d'une courbe empilée : la somme des séries au même instant.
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
    /// L'historique commence après le début de la période choisie (premiers jours d'usage, base reconstruite).
    var partial = false
    var sensitivity = PerfSensitivity.normale

    static let topSeries = 6

    static func load(_ db: DatabaseQueue, range: PerfRange, titles: [String: (String, String?)]) throws -> PerfData {
        let now = nowMs()
        let since = now - range.ms
        var d = PerfData()
        try db.read { db in
            // Les tranches et l'axe suivent ce qui est mesuré : 9 h d'historique sur « 7 jours » se lisent en tranches
            // de 3 min, pas de 56. Au plus ~180 points par courbe, une minute au moins.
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
        // Les six sessions les plus lourdes en moyenne ont leur couleur ; les autres sont regroupées.
        let top = Array(self.stats.prefix(Self.topSeries))
        let name = Dictionary(top.map { ($0.sessionID, $0.label) }, uniquingKeysWith: { a, _ in a })
        let others = L("Autres")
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
        // Chaque série a une valeur à chaque instant (zéro quand la session ne tournait pas), pour un empilement net.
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

/// Seuils de la réactivité de l'hibernation (`MemoryPressure.Sensitivity` côté démon), lus dans les réglages.
struct PerfSensitivity {
    var label: String; var calm: Double; var full: Double
    static let normale = PerfSensitivity(label: "Normale", calm: 50, full: 15)
    static func from(_ raw: String?) -> PerfSensitivity {
        switch raw?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
        case "douce": PerfSensitivity(label: "Douce", calm: 35, full: 10)
        case "forte": PerfSensitivity(label: "Forte", calm: 65, full: 25)
        default: .normale
        }
    }
}

/// Serveurs MCP et autres sous-processus des sessions ouvertes (`tools.mcp`), pour la vue Performance.
struct PerfHeavy {
    enum Kind { case used, idle, undeclared, other }
    struct Row: Identifiable { var name: String; var bytes: Int64; var copies: Int; var calls: Int; var kind: Kind; var id: String { name } }
    var rows: [Row] = []
    var mcpBytes: Int64 = 0
    var mcpCopies = 0
    var idleBytes: Int64 = 0
    var idleNames: [String] = []
    var undeclaredBytes: Int64 = 0
    /// Sessions qui font tourner ces serveurs : les endormir puis les réveiller les relance sans eux.
    var undeclaredSessions: [String] = []

    init(_ r: JSONValue) {
        let w = r["weight"]
        mcpBytes = w?["mcp_bytes"]?.intValue ?? 0
        mcpCopies = Int(w?["mcp_copies"]?.intValue ?? 0)
        idleBytes = w?["idle_mcp_bytes"]?.intValue ?? 0
        idleNames = w?["idle_mcp"]?.stringArray ?? []
        undeclaredBytes = w?["undeclared_mcp_bytes"]?.intValue ?? 0
        undeclaredSessions = w?["undeclared_sessions"]?.stringArray ?? []
        // Un serveur déclaré dans plusieurs profils ou dépôts revient une fois par déclaration, avec les mêmes processus :
        // on garde la plus grosse mesure par nom, et le plus d'appels.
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
