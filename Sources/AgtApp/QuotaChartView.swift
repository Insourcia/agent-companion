// Porté d'Agent Burn (MIT, voir THIRD_PARTY_NOTICES.md) : QuotaChart.swift, style « minimal » du Split Deck.
import AgtCore
import AgtQuota
import AppKit
import Charts
import SwiftUI

/// Courbe d'une fenêtre jusqu'à sa réinitialisation : le relevé (segments droits entre ses changements, où le curseur se pose exactement), le rythme régulier en pointillé
/// (100 % à l'ouverture, 0 % à la réinitialisation) avec l'écart en vert ou en rouge, la prévision en tirets
/// jusqu'à « ~X % à la réinitialisation » ou « Vide <heure> », la bande hachurée « Bloqué » entre l'épuisement
/// projeté et la réinitialisation, et le trait « Maintenant ». Glisser sur la courbe lit une heure donnée.
/// Après une remise à zéro anticipée, la partie d'avant reste tracée en retrait et le cycle repart de 100 %.
struct QuotaChartView: View {
    @Environment(\.theme) private var theme
    let forecast: QuotaForecast
    let samples: [QuotaSample]
    /// Relevés d'avant une remise à zéro anticipée ; vide sans remise.
    var earlier: [QuotaSample] = []
    let tint: Color
    let now: Date
    var height: CGFloat = 150
    /// Version de la fenêtre de la barre des menus : faute de largeur, les textes du pointillé, de la bande
    /// « Bloqué » et de la fin projetée se chevauchent ; le verdict au-dessus de la courbe les dit déjà.
    var compact = false
    @State private var selected: Date?

    private var domain: ClosedRange<Date> {
        let end = max(now, forecast.reset)
        return forecast.start...max(forecast.start.addingTimeInterval(1), end)
    }
    private var drawn: [QuotaSample] { QuotaCurve.smoothed(samples) }
    private var drawnEarlier: [QuotaSample] { QuotaCurve.smoothed(earlier) }
    private var earlyReset: Date? { forecast.cycleStart == nil ? nil : forecast.cycleOpen }
    private var segments: [QuotaCurve.DeltaSegment] { QuotaCurve.deltaSegments(drawn, forecast: forecast) }
    private var showsForecast: Bool { forecast.projectedUse != nil }
    private var runsOut: Bool { showsForecast && forecast.projectedEnd < forecast.reset }
    private var cursor: Date { selected ?? forecast.observedAt }
    private var reading: QuotaCurve.Reading { QuotaCurve.reading(at: cursor, drawn, earlier: drawnEarlier, forecast: forecast) }

    var body: some View {
        Chart {
            RuleMark(x: .value("Date", domain.lowerBound)).foregroundStyle(.clear)
            RuleMark(x: .value("Date", domain.upperBound)).foregroundStyle(.clear)
            if runsOut { lockoutBand }
            paceBand
            idealLine
            if !compact { paceLabel }
            earlierLine
            if let earlyReset { resetMark(earlyReset) }
            recordedLine
            if showsForecast {
                forecastLine
                forecastEnd
            }
            if domain.contains(forecast.reset) {
                RuleMark(x: .value("Date", forecast.reset))
                    .foregroundStyle(theme.muted.opacity(0.55)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            cursorMarks
        }
        .chartXScale(domain: domain.lowerBound...domain.upperBound, range: .plotDimension(endPadding: 0))
        // Marge au-dessus de 100 % pour l'étiquette « Maintenant ».
        .chartYScale(domain: 0...100, range: .plotDimension(endPadding: 16))
        .chartXSelection(value: $selected)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 100]) { value in
                let baseline = value.as(Int.self) == 0
                AxisGridLine(stroke: StrokeStyle(lineWidth: baseline ? 1 : 0.5, dash: baseline ? [] : [3, 5]))
                    .foregroundStyle(baseline ? theme.muted.opacity(0.5) : theme.line)
                AxisValueLabel {
                    if let n = value.as(Int.self) { Text("\(n) %").foregroundStyle(theme.muted).monospacedDigit() }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: QuotaCurve.gridDates(domain)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(theme.line)
            }
            AxisMarks(values: [domain.lowerBound, domain.upperBound]) { value in
                AxisValueLabel(anchor: value.index == 0 ? .topLeading : .topTrailing, collisionResolution: .disabled) {
                    if let d = value.as(Date.self) {
                        Text(QuotaText.edge(d, isStart: value.index == 0, forecast: forecast)).foregroundStyle(theme.muted).monospacedDigit()
                    }
                }
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Prévision du quota")
        .accessibilityValue(accessibilityValue)
        .help(forecast.rhythm == nil
              ? "Glisser sur la courbe pour lire ce qui reste à toute heure. La courbe relie les changements du relevé, donné au point près ; elle reste plate pendant une pause. Le pointillé est le rythme régulier jusqu'à la réinitialisation ; les tirets prolongent le rythme observé. La zone est verte quand il reste plus que le rythme régulier, rouge quand il reste moins."
              : "Glisser sur la courbe pour lire ce qui reste à toute heure. La courbe relie les changements du relevé, donné au point près ; elle reste plate pendant une pause. Le pointillé est le rythme régulier jusqu'à la réinitialisation ; les tirets mènent tout droit à l'épuisement ou à la réinitialisation prévus d'après ton rythme des 14 derniers jours, heure par heure, les jours récents comptant plus. La zone est verte quand il reste plus que le rythme régulier, rouge quand il reste moins.")
    }

    private var accessibilityValue: String {
        var parts = [L(format: "%@ restants", reading.value.map(QuotaText.percent) ?? "—")]
        if let d = reading.paceDelta { parts.append(QuotaText.pace(d)) }
        if showsForecast {
            parts.append(runsOut ? L(format: "vide %@", QuotaText.runOut(forecast))
                                 : L(format: "environ %@ à la réinitialisation", QuotaText.percent(forecast.projectedRemaining)))
        }
        return parts.joined(separator: ", ")
    }

    /// Hachures entre l'épuisement projeté et la réinitialisation : le temps sans quota.
    @ChartContentBuilder private var lockoutBand: some ChartContent {
        RectangleMark(xStart: .value("Vide", forecast.projectedEnd), xEnd: .value("Réinitialisation", forecast.reset),
                      yStart: .value("Bas", 0), yEnd: .value("Haut", 100))
            .foregroundStyle(lockoutHatch)
            .annotation(position: .overlay, alignment: .center) {
                if !compact {
                    VStack(spacing: 2) {
                        Text("Bloqué").font(.system(size: 11, weight: .semibold))
                        Text(QuotaText.duration(forecast.reset.timeIntervalSince(forecast.projectedEnd))).font(.system(size: 10.5)).monospacedDigit()
                    }
                    .foregroundStyle(theme.bad)
                    .fixedSize()
                }
            }
    }

    private var lockoutHatch: ImagePaint {
        let size: CGFloat = 6
        let color = NSColor(theme.bad).withAlphaComponent(0.3)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            color.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 1.6
            for offset in [-size, 0, size] {
                path.move(to: NSPoint(x: offset - 1, y: -1))
                path.line(to: NSPoint(x: offset + size + 1, y: size + 1))
            }
            path.stroke()
            return true
        }
        return ImagePaint(image: Image(nsImage: image))
    }

    @ChartContentBuilder private var paceBand: some ChartContent {
        ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
            ForEach(Array(segment.points.enumerated()), id: \.offset) { _, p in
                AreaMark(x: .value("Date", p.date), yStart: .value("Rythme", p.ideal), yEnd: .value("Relevé", p.recorded),
                         series: .value("Série", "Écart \(index)"))
                    .foregroundStyle((segment.ahead ? theme.ok : theme.bad).opacity(0.2))
                    .interpolationMethod(.linear)
            }
        }
    }

    /// Rythme régulier du cycle en cours ; avant une remise à zéro anticipée, celui de la fenêtre nominale, en retrait.
    @ChartContentBuilder private var idealLine: some ChartContent {
        if let earlyReset {
            ForEach([domain.lowerBound, earlyReset], id: \.self) { d in
                LineMark(x: .value("Date", d), y: .value("Reste", forecast.nominalIdealRemaining(at: d)), series: .value("Série", "Rythme d'avant"))
                    .foregroundStyle(theme.muted.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
            }
        }
        ForEach([forecast.cycleOpen, min(domain.upperBound, forecast.reset)], id: \.self) { d in
            LineMark(x: .value("Date", d), y: .value("Reste", forecast.idealRemaining(at: d)), series: .value("Série", "Rythme"))
                .foregroundStyle(theme.muted)
                .lineStyle(StrokeStyle(lineWidth: 1.25, dash: [3, 4]))
        }
    }

    /// Le cycle d'avant la remise à zéro anticipée, en retrait.
    @ChartContentBuilder private var earlierLine: some ChartContent {
        ForEach(Array(drawnEarlier.enumerated()), id: \.offset) { _, p in
            LineMark(x: .value("Date", p.date), y: .value("Reste", p.remaining), series: .value("Série", "Avant la remise à zéro"))
                .foregroundStyle(theme.muted.opacity(0.55))
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.linear)
        }
    }

    /// Repère de la remise à zéro anticipée.
    @ChartContentBuilder private func resetMark(_ d: Date) -> some ChartContent {
        RuleMark(x: .value("Date", d), yStart: .value("Bas", 0), yEnd: .value("Haut", 100))
            .foregroundStyle(theme.muted.opacity(0.55))
            .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            .annotation(position: .bottom, alignment: .trailing, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                if !compact {
                    Text("remise à zéro \(QuotaText.format(d, "EEE HH:mm"))").font(.system(size: 10)).foregroundStyle(theme.muted).fixedSize()
                }
            }
    }

    /// Nomme le pointillé du côté que le relevé laisse libre : il descend vers la droite, donc un texte dessous
    /// s'étend à gauche et un texte dessus s'étend à droite.
    @ChartContentBuilder private var paceLabel: some ChartContent {
        let d = QuotaCurve.paceLabelDate(forecast)
        let ahead = forecast.remaining >= forecast.idealRemaining(at: forecast.observedAt)
        PointMark(x: .value("Date", d), y: .value("Reste", forecast.idealRemaining(at: d)))
            .symbolSize(0)
            .annotation(position: ahead ? .bottomLeading : .topTrailing, spacing: 2,
                        overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                Text("rythme régulier").font(.system(size: 10)).foregroundStyle(theme.muted).fixedSize()
            }
    }

    @ChartContentBuilder private var recordedLine: some ChartContent {
        ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
            ForEach(Array(segment.points.enumerated()), id: \.offset) { _, p in
                LineMark(x: .value("Date", p.date), y: .value("Reste", p.recorded), series: .value("Série", "Relevé \(index)"))
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 2.25, lineCap: .round, lineJoin: .round))
                    .interpolationMethod(.linear)
            }
        }
    }

    /// La prévision : une droite du relevé à l'épuisement ou à la réinitialisation projetés.
    @ChartContentBuilder private var forecastLine: some ChartContent {
        ForEach([0, 1], id: \.self) { i in
            LineMark(x: .value("Date", i == 0 ? forecast.observedAt : forecast.projectedEnd),
                     y: .value("Reste", i == 0 ? forecast.remaining : forecast.projectedRemaining),
                     series: .value("Série", "Prévision"))
                .foregroundStyle((runsOut ? theme.bad : tint).opacity(0.85))
                .lineStyle(StrokeStyle(lineWidth: 1.75, dash: [5, 4]))
        }
    }

    /// Où la prévision arrive : ce qui restera à la réinitialisation, ou l'heure de l'épuisement.
    @ChartContentBuilder private var forecastEnd: some ChartContent {
        let stroke = runsOut ? theme.bad : tint
        PointMark(x: .value("Date", forecast.projectedEnd), y: .value("Reste", forecast.projectedRemaining))
            .symbol {
                Circle().strokeBorder(stroke, lineWidth: 1.5).background(Circle().fill(theme.panel)).frame(width: 7, height: 7)
            }
            .annotation(position: runsOut ? .topTrailing : forecast.projectedRemaining >= 15 ? .bottomLeading : .topLeading,
                        spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                if !compact {
                    Text(runsOut ? "Vide \(QuotaText.runOut(forecast))" : "~\(QuotaText.percent(forecast.projectedRemaining)) à la réinit.")
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(stroke)
                        .fixedSize()
                }
            }
    }

    @ChartContentBuilder private var cursorMarks: some ChartContent {
        if domain.contains(cursor) {
            if selected == nil {
                RuleMark(x: .value("Date", cursor), yStart: .value("Bas", 0), yEnd: .value("Haut", 100))
                    .foregroundStyle(tint.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 3, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        Text("Maintenant").font(.system(size: 10, weight: .semibold)).foregroundStyle(tint)
                    }
            } else {
                RuleMark(x: .value("Date", cursor)).foregroundStyle(tint.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
            }
            if let v = reading.value {
                let point = PointMark(x: .value("Date", cursor), y: .value("Reste", v))
                    .foregroundStyle(reading.projected ? tint.opacity(0.6) : tint)
                    .symbolSize(reading.projected ? 30 : 48)
                if selected != nil {
                    point.annotation(position: .top, spacing: 8, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        badge
                    }
                } else {
                    point
                }
            }
        }
    }

    private var badge: some View {
        let delta = reading.paceDelta
        let tone = delta.map { $0 < -0.05 ? theme.bad : theme.ok } ?? theme.muted
        return HStack(spacing: 6) {
            Text(QuotaText.format(cursor, forecast.duration <= 86_400 ? "HH:mm" : "EEE HH:mm")).foregroundStyle(theme.muted)
            Text(reading.value.map(QuotaText.percent) ?? "—").foregroundStyle(theme.text)
            if let delta {
                Text("·").foregroundStyle(theme.muted.opacity(0.55))
                Text(QuotaText.pace(delta)).foregroundStyle(tone)
            }
            if reading.projected { Text("projeté").foregroundStyle(theme.muted) }
        }
        .font(.system(size: 11, weight: .medium)).monospacedDigit()
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(.ultraThinMaterial).opacity(0.86))
        .overlay(Capsule().stroke(theme.line, lineWidth: 0.5))
    }
}
