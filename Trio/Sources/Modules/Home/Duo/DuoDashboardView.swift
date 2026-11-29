import Charts
import SwiftUI

/// Plain-language strings shared by the dashboard and the summary prompt.
enum DuoDashboardText {
    static func hourLabel(_ hour: Int) -> String {
        var components = DateComponents()
        components.hour = hour % 24
        let date = Calendar.current.date(from: components) ?? Date()
        return date.formatted(.dateTime.hour())
    }

    static func windowLabel(_ insight: DuoInsightEngine.Insight) -> String {
        "\(hourLabel(insight.windowStartHour))–\(hourLabel(insight.windowEndHour))"
    }

    static func patternSentence(_ insight: DuoInsightEngine.Insight) -> String {
        let window = windowLabel(insight)
        switch insight.kind {
        case .recurringLow:
            return String(localized: "Lows between \(window) on \(insight.hits) of \(insight.checked) days.")
        case .postMealLow:
            return String(localized: "Lows after meals eaten \(window): \(insight.hits) of \(insight.checked) meals.")
        case .postMealHigh:
            return String(localized: "Highs after meals eaten \(window): \(insight.hits) of \(insight.checked) meals.")
        case .overnightHigh:
            return String(localized: "High overnight (\(window)) on \(insight.hits) of \(insight.checked) nights.")
        }
    }

    static func minuteLabel(_ minute: Int) -> String {
        var components = DateComponents()
        components.hour = minute / 60
        components.minute = minute % 60
        let date = Calendar.current.date(from: components) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }
}

/// Right-hand pane of the unfolded iPhone Duo: stats, status and insights.
struct DuoDashboardView: View {
    let state: Home.StateModel
    @Bindable var model: DuoDashboardModel
    let openSetting: (DuoInsightEngine.Setting) -> Void
    let openDestination: (DuoSettingsAdvisor.Destination) -> Void
    let connectHealth: () -> Void
    let openStatistics: () -> Void

    @State private var showUnchanged = false

    @Environment(\.colorScheme) private var colorScheme

    private var units: GlucoseUnits { state.units }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                timeInRangeCard
                recommendationsCard
                lifeFactorsCard
                statTiles
                statusCard
                profileCard
                insightsCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center) {
            Text("Overview")
                .font(.title2.weight(.bold))
            Spacer()
            Picker("Range", selection: $model.range) {
                ForEach(DuoDashboardModel.Range.allCases) { range in
                    Text(range.shortName).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 200)
        }
    }

    // MARK: - Time in range

    private var timeInRangeCard: some View {
        card {
            if model.stats.hasData {
                goalRow
                HStack(spacing: 18) {
                    tirRing
                        .frame(width: 112, height: 112)
                    VStack(alignment: .leading, spacing: 6) {
                        rangeRow(String(localized: "Very high"), model.stats.veryHighPct, .orange)
                        rangeRow(String(localized: "High"), model.stats.highPct, .yellow)
                        rangeRow(String(localized: "In range"), model.stats.inRangePct, .green, bold: true)
                        rangeRow(String(localized: "Low"), model.stats.lowPct, .red)
                        rangeRow(String(localized: "Very low"), model.stats.veryLowPct, Color(red: 0.6, green: 0, blue: 0))
                    }
                }
            } else {
                emptyState(model.isLoading ? String(localized: "Loading…") : String(localized: "No glucose readings in this range yet."))
            }
        }
    }

    /// The score being optimized: time 70–140 and how close the average is to 100.
    private var goalRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(Int(model.stats.tightRangePct.rounded()))%")
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundStyle(Color.green)
            Text("time 70–140")
                .font(.subheadline.weight(.semibold))
            Spacer()
            if let mean = model.stats.mean {
                Text("avg \(Int(mean.rounded()).formatted(for: units)) · goal \(100.formatted(for: units))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var tirRing: some View {
        let segments: [(Double, Color)] = [
            (model.stats.veryLowPct, Color(red: 0.6, green: 0, blue: 0)),
            (model.stats.lowPct, .red),
            (model.stats.inRangePct, .green),
            (model.stats.highPct, .yellow),
            (model.stats.veryHighPct, .orange)
        ]
        return ZStack {
            Circle().stroke(Color.secondary.opacity(0.15), lineWidth: 12)
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let start = segments.prefix(index).reduce(0) { $0 + $1.0 } / 100
                Circle()
                    .trim(from: start, to: start + segment.0 / 100)
                    .stroke(segment.1, style: StrokeStyle(lineWidth: 12, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: 0) {
                Text("\(Int(model.stats.inRangePct.rounded()))%")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                Text("in range")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(Int(model.stats.inRangePct.rounded())) percent in range"))
    }

    private func rangeRow(_ name: String, _ pct: Double, _ color: Color, bold: Bool = false) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(name)
                .font(.subheadline.weight(bold ? .semibold : .regular))
            Spacer(minLength: 8)
            Text(pct < 1 && pct > 0 ? String(format: "%.1f%%", pct) : "\(Int(pct.rounded()))%")
                .font(.subheadline.monospacedDigit().weight(bold ? .semibold : .regular))
        }
    }

    // MARK: - Recommendations

    private var actionable: [DuoSettingsAdvisor.Review] {
        model.advice.reviews.filter { $0.verdict == .change || $0.verdict == .heldForLows }
    }

    private var unchanged: [DuoSettingsAdvisor.Review] {
        model.advice.reviews.filter { $0.verdict != .change && $0.verdict != .heldForLows }
    }

    private var recommendationsCard: some View {
        card(title: String(localized: "Recommendations")) {
            VStack(alignment: .leading, spacing: 12) {
                if model.advice.lowGuardActive {
                    Label(
                        "Lows come first: changes that add insulin are held until time low is under 4% and under 54 is under 1%.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.subheadline)
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if model.advice.reviews.isEmpty {
                    emptyState(model.isLoading ? String(localized: "Reviewing your settings…") : String(localized: "No data to review yet."))
                } else if actionable.isEmpty {
                    Label("No changes recommended right now. Every setting was reviewed; details below.", systemImage: "checkmark.seal")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(DuoSettingsAdvisor.Group.allCases.filter { $0 != .unchanged }, id: \.self) { group in
                        let items = actionable.filter { $0.group == group }
                        if !items.isEmpty {
                            Text(group.title.uppercased())
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(items) { reviewRow($0) }
                        }
                    }
                }

                if !unchanged.isEmpty {
                    DisclosureGroup(isExpanded: $showUnchanged) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(unchanged) { review in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(review.name).font(.subheadline.weight(.medium))
                                        Spacer()
                                        Text(review.current).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                    Text(review.evidence)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        Text("Reviewed, no change (\(unchanged.count))").font(.subheadline)
                    }
                }

                Text(
                    "Based on the last \(model.advice.days) days. Change one setting at a time and give it 3 or more days before the next. Nothing is changed automatically; review changes with your diabetes care team."
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func reviewRow(_ review: DuoSettingsAdvisor.Review) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(review.name).font(.subheadline.weight(.semibold))
                Spacer()
                if review.verdict == .heldForLows {
                    Text("On hold").font(.caption.weight(.semibold)).foregroundStyle(Color.red)
                }
            }
            if let suggested = review.suggested {
                HStack(spacing: 6) {
                    Text(review.current).foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                    Text(suggested).fontWeight(.semibold)
                }
                .font(.subheadline.monospacedDigit())
            }
            Text(review.evidence)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                openDestination(review.destination)
            } label: {
                Label("Open setting", systemImage: "slider.horizontal.3").font(.subheadline)
            }
            .buttonStyle(.bordered)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }

    // MARK: - Life factors

    private var lifeFactorsCard: some View {
        card(title: String(localized: "Exercise, sleep & stress")) {
            VStack(alignment: .leading, spacing: 10) {
                if !model.healthConnected {
                    Text("Connect Apple Health to see how workouts, sleep, heart rate variability, resting heart rate and steps affect your glucose. Trio only reads these; nothing is shared.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: connectHealth) {
                        Label("Connect Apple Health", systemImage: "heart.text.square")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if model.advice.lifeFactors.isEmpty {
                    if model.healthConnected {
                        Text("No clear effects yet. Comparisons need at least 3 days on each side (for example, 3 short and 3 full nights of sleep).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    ForEach(model.advice.lifeFactors) { factor in
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(factor.title).font(.subheadline.weight(.semibold))
                                Text(factor.finding)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } icon: {
                            Image(systemName: factor.icon).foregroundStyle(Color.accentColor)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Stat tiles

    private var statTiles: some View {
        let stats = model.stats
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            tile(
                String(localized: "Average"),
                stats.mean.map { Int($0.rounded()).formatted(for: units) } ?? "–",
                units.rawValue
            )
            tile(
                String(localized: "GMI"),
                stats.gmiPct.map { String(format: "%.1f%%", $0) } ?? "–",
                String(localized: "estimated A1c")
            )
            tile(
                String(localized: "Variability"),
                stats.cvPct.map { "\(Int($0.rounded()))%" } ?? "–",
                String(localized: "CV, goal ≤ 36%"),
                warn: (stats.cvPct ?? 0) > 36
            )
            tile(
                String(localized: "CGM active"),
                stats.hasData ? "\(Int(stats.coveragePct.rounded()))%" : "–",
                String(localized: "\(stats.readingCount) readings"),
                warn: stats.hasData && stats.coveragePct < 70
            )
        }
    }

    private func tile(_ title: String, _ value: String, _ caption: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 22, weight: .semibold, design: .rounded))
                .foregroundStyle(warn ? Color.orange : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.chart))
    }

    // MARK: - Status

    private var statusCard: some View {
        card(title: String(localized: "Status")) {
            VStack(spacing: 10) {
                statusRow(
                    icon: "arrow.triangle.2.circlepath",
                    tint: loopTint,
                    title: String(localized: "Loop"),
                    value: state.lastLoopDate == .distantPast
                        ? String(localized: "Not yet")
                        : state.lastLoopDate.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
                )
                statusRow(
                    icon: "drop.fill",
                    tint: .insulin,
                    title: String(localized: "Insulin on board"),
                    value: "\(NSDecimalNumber(decimal: state.currentIOB).doubleValue.formatted(.number.precision(.fractionLength(0 ... 2)))) U"
                )
                if let eventual = state.eventualBG {
                    statusRow(
                        icon: "arrow.right.circle",
                        tint: .secondary,
                        title: String(localized: "Eventual glucose"),
                        value: eventual.formatted(withUnits: units)
                    )
                }
                statusRow(
                    icon: "cross.vial",
                    tint: .secondary,
                    title: state.pumpName.isEmpty ? String(localized: "Pump") : state.pumpName,
                    value: pumpText
                )
                statusRow(
                    icon: "sensor.tag.radiowaves.forward",
                    tint: .secondary,
                    title: String(localized: "Sensor"),
                    value: sensorText
                )
            }
        }
    }

    private var loopTint: Color {
        let age = Date().timeIntervalSince(state.lastLoopDate)
        if age <= 5 * 60 { return .loopGreen }
        if age <= 10 * 60 { return .loopYellow }
        return .loopRed
    }

    private var pumpText: String {
        var parts: [String] = []
        if let reservoir = state.reservoir {
            parts.append("\(NSDecimalNumber(decimal: reservoir).intValue) U")
        }
        if let percent = state.battery?.percent {
            parts.append("\(percent)% " + String(localized: "battery"))
        }
        if let expires = state.pumpExpiresAtDate {
            parts.append(String(localized: "ends") + " " + expires.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
        }
        return parts.isEmpty ? "–" : parts.joined(separator: " · ")
    }

    private var sensorText: String {
        if let warmup = state.cgmWarmupEndsAt, warmup > Date() {
            return String(localized: "warming up,") + " " + warmup.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        }
        if let expires = state.cgmSensorExpiresAt {
            return String(localized: "ends") + " " + expires.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        }
        if let last = state.lastGlucoseDate {
            return String(localized: "last reading") + " " + last.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        }
        return "–"
    }

    private func statusRow(icon: String, tint: Color, title: String, value: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 24)
            Text(title).font(.subheadline)
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: - Daily profile

    private func display(_ mgdl: Double) -> Double {
        units == .mmolL ? mgdl * 0.0555 : mgdl
    }

    private var profileCard: some View {
        card(title: String(localized: "Daily pattern"), trailing: AnyView(
            Button(action: openStatistics) {
                Text("All stats").font(.subheadline)
            }
        )) {
            if model.profile.count >= 6 {
                Chart {
                    RectangleMark(
                        xStart: .value("Start", 0),
                        xEnd: .value("End", 23),
                        yStart: .value("Low", display(70)),
                        yEnd: .value("High", display(180))
                    )
                    .foregroundStyle(Color.green.opacity(0.10))

                    ForEach(model.profile) { hour in
                        AreaMark(
                            x: .value("Hour", hour.hour),
                            yStart: .value("10th", display(hour.p10)),
                            yEnd: .value("90th", display(hour.p90)),
                            series: .value("Band", "outer")
                        )
                        .foregroundStyle(Color.blue.opacity(0.15))
                        .interpolationMethod(.catmullRom)

                        AreaMark(
                            x: .value("Hour", hour.hour),
                            yStart: .value("25th", display(hour.p25)),
                            yEnd: .value("75th", display(hour.p75)),
                            series: .value("Band", "inner")
                        )
                        .foregroundStyle(Color.blue.opacity(0.30))
                        .interpolationMethod(.catmullRom)

                        LineMark(x: .value("Hour", hour.hour), y: .value("Median", display(hour.median)))
                            .foregroundStyle(Color.blue)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                            .interpolationMethod(.catmullRom)
                    }
                }
                .chartXScale(domain: 0 ... 23)
                .chartXAxis {
                    AxisMarks(values: [0, 6, 12, 18]) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let hour = value.as(Int.self) { Text(DuoDashboardText.hourLabel(hour)) }
                        }
                    }
                }
                .frame(height: 150)
                Text("Median, with the middle 50% and 80% of readings for each hour.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                emptyState(String(localized: "Not enough readings to draw a daily pattern yet."))
            }
        }
    }

    // MARK: - Insights

    private var insightsCard: some View {
        card(title: String(localized: "Summary & patterns")) {
            VStack(alignment: .leading, spacing: 12) {
                if let summary = model.summary {
                    Text(summary)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.summaryUsesModel {
                        Label("Summary written on this iPhone by Apple Intelligence", systemImage: "apple.intelligence")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if !model.insights.hasEnoughData {
                    Text(
                        "Patterns and setting suggestions need \(DuoInsightEngine.minimumDays) days with good CGM coverage in the last two weeks (\(model.insights.qualifyingDays) so far)."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if model.insights.insights.isEmpty {
                    Label("No repeating lows or highs found in the last two weeks.", systemImage: "checkmark.seal")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.insights.insights) { insight in
                        insightRow(insight)
                        if insight.id != model.insights.insights.last?.id { Divider() }
                    }
                }

                if model.insights.insights.contains(where: { $0.suggestion != nil }) {
                    Text(
                        "Suggestions come from simple rules applied to your own readings and are capped at a 10% change. They are never applied automatically. Review any change with your diabetes care team before saving it."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func insightRow(_ insight: DuoInsightEngine.Insight) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(DuoDashboardText.patternSentence(insight))
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: icon(for: insight.kind))
                    .foregroundStyle(insight.kind == .recurringLow || insight.kind == .postMealLow ? Color.red : Color.orange)
            }

            if let suggestion = insight.suggestion {
                VStack(alignment: .leading, spacing: 6) {
                    Text(suggestionText(suggestion))
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        openSetting(suggestion.setting)
                    } label: {
                        Label(
                            suggestion.setting == .basal ? String(localized: "Review basal rates") : String(localized: "Review carb ratios"),
                            systemImage: "slider.horizontal.3"
                        )
                        .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
            }
        }
    }

    private func icon(for kind: DuoInsightEngine.Kind) -> String {
        switch kind {
        case .postMealLow,
             .recurringLow: return "arrow.down.circle.fill"
        case .overnightHigh: return "moon.fill"
        case .postMealHigh: return "fork.knife.circle.fill"
        }
    }

    private func suggestionText(_ suggestion: DuoInsightEngine.Suggestion) -> String {
        let pct = Int((suggestion.change * 100).rounded())
        let signed = pct > 0 ? "+\(pct)%" : "\(pct)%"
        let from = DuoDashboardText.minuteLabel(suggestion.segmentStartMinute)
        switch suggestion.setting {
        case .basal:
            let current = suggestion.currentValue.formatted(.number.precision(.fractionLength(2 ... 3)))
            let proposed = suggestion.suggestedValue.formatted(.number.precision(.fractionLength(2 ... 3)))
            return String(localized: "Consider basal from \(from): \(current) → \(proposed) U/h (\(signed))")
        case .carbRatio:
            let current = suggestion.currentValue.formatted(.number.precision(.fractionLength(0 ... 1)))
            let proposed = suggestion.suggestedValue.formatted(.number.precision(.fractionLength(0 ... 1)))
            return String(localized: "Consider carb ratio from \(from): 1:\(current) → 1:\(proposed) g/U (\(signed))")
        }
    }

    // MARK: - Building blocks

    private func card<Content: View>(
        title: String? = nil,
        trailing: AnyView? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    if let trailing { trailing }
                }
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color.chart))
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 60)
    }
}
