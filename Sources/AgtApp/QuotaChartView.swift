// Ported from Agent Burn (MIT, see THIRD_PARTY_NOTICES.md): QuotaChart.swift, "minimal" style of the Split Deck.
import AgtCore
import AgtQuota
import AppKit
import Charts
import SwiftUI

/// Curve of a window up to its reset: the samples (straight segments between changes, where the cursor lands
/// exactly), the steady pace as a dotted line (100 % at opening, 0 % at reset) with the gap in green or red, the
/// forecast as dashes up to "~X % à la réinitialisation" or "Vide <heure>", the hatched "Bloqué" band between the
/// projected exhaustion and the reset, and the "Maintenant" line. Dragging over the curve reads a given time.
/// After an early reset, the earlier part stays drawn dimmed and the cycle restarts from 100 %.
struct QuotaChartView: View {
    @Environment(\.theme) private var theme
    let forecast: QuotaForecast
    let samples: [QuotaSample]
    /// Samples from before an early reset; empty when there was none.
    var earlier: [QuotaSample] = []
    let tint: Color
    let now: Date
    var height: CGFloat = 150
    /// Menu bar window version: for lack of width, the labels of the dotted line, of the "Bloqué" band
    /// and of the projected end overlap; the verdict above the curve already says it.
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
    /// The reading is over an hour old: the marker says so instead of "Now", and nothing is projected from it.
    private var late: Bool { now.timeIntervalSince(forecast.observedAt) > QuotaForecast.oldAfter }
    private var showsForecast: Bool { forecast.projectedUse != nil && !forecast.isOld(at: now) }
    private var runsOut: Bool { showsForecast && forecast.projectedEnd < forecast.reset }
    private var cursor: Date { selected ?? forecast.observedAt }
    private var reading: QuotaCurve.Reading {
        var r = QuotaCurve.reading(at: cursor, drawn, earlier: drawnEarlier, forecast: forecast)
        if r.projected, forecast.isOld(at: now) { r.value = nil }
        return r
    }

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
        // Margin above 100 % for the "Maintenant" label.
        .chartYScale(domain: 0...100, range: .plotDimension(endPadding: 16))
        .chartXSelection(value: $selected)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 100]) { value in
                let baseline = value.as(Int.self) == 0
                AxisGridLine(stroke: StrokeStyle(lineWidth: baseline ? 1 : 0.5, dash: baseline ? [] : [3, 5]))
                    .foregroundStyle(baseline ? theme.muted.opacity(0.5) : theme.line)
                AxisValueLabel {
                    if let n = value.as(Int.self) { Text("\(n)%").foregroundStyle(theme.muted).monospacedDigit() }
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
        .accessibilityLabel("Quota forecast")
        .accessibilityValue(accessibilityValue)
        .help(forecast.rhythm == nil
              ? "Drag along the curve to read what is left at any time. The curve joins the changes in the reading, which is given to the nearest point; it stays flat during a break. The dotted line is the steady pace until the reset; the dashes extend the observed pace. The area is green when more is left than the steady pace, red when less is left."
              : "Drag along the curve to read what is left at any time. The curve joins the changes in the reading, which is given to the nearest point; it stays flat during a break. The dotted line is the steady pace until the reset; the dashes lead straight to the run-out or the reset predicted from your pace over the last 14 days, hour by hour, recent days counting more. The area is green when more is left than the steady pace, red when less is left.")
    }

    private var accessibilityValue: String {
        var parts = [L(format: "%@ left", reading.value.map(QuotaText.percent) ?? "—")]
        if late { parts.append(L(format: "read %@", QuotaText.readDate(forecast.observedAt, now: now))) }
        if !forecast.isOld(at: now), let d = reading.paceDelta { parts.append(QuotaText.pace(d)) }
        if showsForecast {
            parts.append(runsOut ? L(format: "empty %@", QuotaText.runOut(forecast))
                                 : L(format: "about %@ at reset", QuotaText.percent(forecast.projectedRemaining)))
        }
        return parts.joined(separator: ", ")
    }

    /// Hatching between the projected exhaustion and the reset: the time without quota.
    @ChartContentBuilder private var lockoutBand: some ChartContent {
        RectangleMark(xStart: .value("Empty", forecast.projectedEnd), xEnd: .value("Reset", forecast.reset),
                      yStart: .value("Low", 0), yEnd: .value("High", 100))
            .foregroundStyle(lockoutHatch)
            .annotation(position: .overlay, alignment: .center) {
                if !compact {
                    VStack(spacing: 2) {
                        Text("Blocked").font(.system(size: 11, weight: .semibold))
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
                AreaMark(x: .value("Date", p.date), yStart: .value("Pace", p.ideal), yEnd: .value("Reading", p.recorded),
                         series: .value("Series", "Gap \(index)"))
                    .foregroundStyle((segment.ahead ? theme.ok : theme.bad).opacity(0.2))
                    .interpolationMethod(.linear)
            }
        }
    }

    /// Steady pace of the current cycle; before an early reset, that of the nominal window, dimmed.
    @ChartContentBuilder private var idealLine: some ChartContent {
        if let earlyReset {
            ForEach([domain.lowerBound, earlyReset], id: \.self) { d in
                LineMark(x: .value("Date", d), y: .value("Left", forecast.nominalIdealRemaining(at: d)), series: .value("Series", "Previous pace"))
                    .foregroundStyle(theme.muted.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
            }
        }
        ForEach([forecast.cycleOpen, min(domain.upperBound, forecast.reset)], id: \.self) { d in
            LineMark(x: .value("Date", d), y: .value("Left", forecast.idealRemaining(at: d)), series: .value("Series", "Pace"))
                .foregroundStyle(theme.muted)
                .lineStyle(StrokeStyle(lineWidth: 1.25, dash: [3, 4]))
        }
    }

    /// The cycle from before the early reset, dimmed.
    @ChartContentBuilder private var earlierLine: some ChartContent {
        ForEach(Array(drawnEarlier.enumerated()), id: \.offset) { _, p in
            LineMark(x: .value("Date", p.date), y: .value("Left", p.remaining), series: .value("Series", "Before reset"))
                .foregroundStyle(theme.muted.opacity(0.55))
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.linear)
        }
    }

    /// Marker of the early reset.
    @ChartContentBuilder private func resetMark(_ d: Date) -> some ChartContent {
        RuleMark(x: .value("Date", d), yStart: .value("Low", 0), yEnd: .value("High", 100))
            .foregroundStyle(theme.muted.opacity(0.55))
            .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            .annotation(position: .bottom, alignment: .trailing, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                if !compact {
                    Text("reset \(QuotaText.format(d, "EEE HH:mm"))").font(.system(size: 10)).foregroundStyle(theme.muted).fixedSize()
                }
            }
    }

    /// Labels the dotted line on the side the samples leave free: it slopes down to the right, so a label below
    /// extends to the left and a label above extends to the right.
    @ChartContentBuilder private var paceLabel: some ChartContent {
        let d = QuotaCurve.paceLabelDate(forecast)
        let ahead = forecast.remaining >= forecast.idealRemaining(at: forecast.observedAt)
        PointMark(x: .value("Date", d), y: .value("Left", forecast.idealRemaining(at: d)))
            .symbolSize(0)
            .annotation(position: ahead ? .bottomLeading : .topTrailing, spacing: 2,
                        overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                Text("steady pace").font(.system(size: 10)).foregroundStyle(theme.muted).fixedSize()
            }
    }

    @ChartContentBuilder private var recordedLine: some ChartContent {
        ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
            ForEach(Array(segment.points.enumerated()), id: \.offset) { _, p in
                LineMark(x: .value("Date", p.date), y: .value("Left", p.recorded), series: .value("Series", "Reading \(index)"))
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 2.25, lineCap: .round, lineJoin: .round))
                    .interpolationMethod(.linear)
            }
        }
    }

    /// The forecast: a straight line from the samples to the projected exhaustion or reset.
    @ChartContentBuilder private var forecastLine: some ChartContent {
        ForEach([0, 1], id: \.self) { i in
            LineMark(x: .value("Date", i == 0 ? forecast.observedAt : forecast.projectedEnd),
                     y: .value("Left", i == 0 ? forecast.remaining : forecast.projectedRemaining),
                     series: .value("Series", "Forecast"))
                .foregroundStyle((runsOut ? theme.bad : tint).opacity(0.85))
                .lineStyle(StrokeStyle(lineWidth: 1.75, dash: [5, 4]))
        }
    }

    /// Where the forecast ends: what will be left at the reset, or the time of exhaustion.
    @ChartContentBuilder private var forecastEnd: some ChartContent {
        let stroke = runsOut ? theme.bad : tint
        PointMark(x: .value("Date", forecast.projectedEnd), y: .value("Left", forecast.projectedRemaining))
            .symbol {
                Circle().strokeBorder(stroke, lineWidth: 1.5).background(Circle().fill(theme.panel)).frame(width: 7, height: 7)
            }
            .annotation(position: runsOut ? .topTrailing : forecast.projectedRemaining >= 15 ? .bottomLeading : .topLeading,
                        spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                if !compact {
                    Text(runsOut ? "Empty \(QuotaText.runOut(forecast))" : "~\(QuotaText.percent(forecast.projectedRemaining)) at reset")
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(stroke)
                        .fixedSize()
                }
            }
    }

    @ChartContentBuilder private var cursorMarks: some ChartContent {
        if domain.contains(cursor) {
            if selected == nil {
                RuleMark(x: .value("Date", cursor), yStart: .value("Low", 0), yEnd: .value("High", 100))
                    .foregroundStyle(tint.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 3, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        Text(late ? "Last reading" : "Now").font(.system(size: 10, weight: .semibold)).foregroundStyle(tint)
                    }
            } else {
                RuleMark(x: .value("Date", cursor)).foregroundStyle(tint.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
            }
            if let v = reading.value {
                let point = PointMark(x: .value("Date", cursor), y: .value("Left", v))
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
            if reading.projected { Text("projected").foregroundStyle(theme.muted) }
        }
        .font(.system(size: 11, weight: .medium)).monospacedDigit()
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(.ultraThinMaterial).opacity(0.86))
        .overlay(Capsule().stroke(theme.line, lineWidth: 0.5))
    }
}
