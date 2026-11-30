import SwiftUI
import WidgetKit

// MARK: - Theme

/// Green-phosphor terminal look shared by every "Term" complication.
enum Term {
    static let green = Color(red: 0.36, green: 1.0, blue: 0.45)
    static let dim = Color(red: 0.36, green: 1.0, blue: 0.45).opacity(0.5)
    static let faint = Color(red: 0.36, green: 1.0, blue: 0.45).opacity(0.18)
    static let amber = Color(red: 1.0, green: 0.74, blue: 0.25)
    static let red = Color(red: 1.0, green: 0.38, blue: 0.32)

    static func font(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

private extension View {
    func phosphor(_ color: Color = Term.green) -> some View {
        foregroundStyle(color).shadow(color: color.opacity(0.55), radius: 1.2)
    }
}

/// Thin horizontal lines over content, like an old CRT.
private struct Scanlines: View {
    var body: some View {
        Canvas { context, size in
            var y: CGFloat = 0
            while y < size.height {
                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 0.6)), with: .color(.black.opacity(0.35)))
                y += 2
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Home timeline (solar, lock, weather, heart rate)

struct TermHomeEntry: TimelineEntry {
    let date: Date
    let home: HomeSnapshot?
    let bpm: Double?

    static let sample = TermHomeEntry(date: Date(), home: .sample, bpm: 72)
}

struct TermHomeProvider: TimelineProvider {
    /// watchOS budgets roughly four refreshes an hour for a complication.
    private static let refresh: TimeInterval = 15 * 60

    func placeholder(in _: Context) -> TermHomeEntry { .sample }

    func getSnapshot(in context: Context, completion: @escaping (TermHomeEntry) -> Void) {
        if context.isPreview {
            completion(.sample)
            return
        }
        Task { completion(await Self.load()) }
    }

    func getTimeline(in _: Context, completion: @escaping (Timeline<TermHomeEntry>) -> Void) {
        Task {
            let entry = await Self.load()
            completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(Self.refresh))))
        }
    }

    private static func load() async -> TermHomeEntry {
        async let home = HomeStore.refresh()
        async let heart = HeartStore.latest()
        let (snapshot, beat) = await (home, heart)
        return TermHomeEntry(date: Date(), home: snapshot, bpm: beat?.bpm)
    }
}

// MARK: - Circular views

private struct TermSolarView: View {
    let entry: TermHomeEntry

    private var kw: Double? { entry.home?.solarW.map { max(0, $0) / 1000 } }

    var body: some View {
        ZStack {
            Circle().stroke(Term.faint, lineWidth: 4)
            Circle()
                .trim(from: 0, to: min(1, (kw ?? 0) / TerminalEntities.solarPeakKW))
                .stroke(Term.green, style: StrokeStyle(lineWidth: 4, lineCap: .butt))
                .rotationEffect(.degrees(-90))
                .shadow(color: Term.green.opacity(0.6), radius: 1.5)
            VStack(spacing: -1) {
                Text(kw.map { String(format: "%.1f", $0) } ?? "--")
                    .font(Term.font(13, .bold)).phosphor()
                Text(entry.home?.solarKWh.map { String(format: "%.0fkWh", $0) } ?? "kWh")
                    .font(Term.font(7.5)).phosphor(Term.dim)
            }
            .minimumScaleFactor(0.6)
        }
        .padding(2)
    }
}

private struct TermLockView: View {
    let entry: TermHomeEntry

    private var state: String { entry.home?.lock ?? "unknown" }
    private var color: Color {
        switch state {
        case "locked": return Term.green
        case "unlocked",
             "open": return Term.red
        default: return Term.amber
        }
    }

    private var label: String {
        switch state {
        case "locked": return "LOCK"
        case "unlocked": return "OPEN"
        case "jammed": return "JAM"
        default: return "----"
        }
    }

    var body: some View {
        VStack(spacing: 1) {
            Image(systemName: state == "locked" ? "lock.fill" : "lock.open.fill")
                .font(.system(size: 15, weight: .semibold)).phosphor(color)
            Text(label).font(Term.font(9, .bold)).phosphor(color)
        }
    }
}

private struct TermHeartView: View {
    let entry: TermHomeEntry

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "heart.fill").font(.system(size: 11)).phosphor(Term.red)
            Text(entry.bpm.map { String(Int($0.rounded())) } ?? "--")
                .font(Term.font(15, .bold)).phosphor()
            Text("BPM").font(Term.font(7)).phosphor(Term.dim)
        }
        .minimumScaleFactor(0.6)
    }
}

private func weatherSymbol(_ condition: String?) -> String {
    switch condition ?? "" {
    case "sunny": return "sun.max.fill"
    case "clear-night": return "moon.stars.fill"
    case "partlycloudy": return "cloud.sun.fill"
    case "cloudy": return "cloud.fill"
    case "rainy": return "cloud.rain.fill"
    case "pouring": return "cloud.heavyrain.fill"
    case "lightning",
         "lightning-rainy": return "cloud.bolt.rain.fill"
    case "fog": return "cloud.fog.fill"
    case "windy",
         "windy-variant": return "wind"
    case "hail",
         "snowy",
         "snowy-rainy": return "cloud.snow.fill"
    default: return "thermometer.medium"
    }
}

private func temperatureText(_ entry: TermHomeEntry) -> String {
    entry.home?.temperature.map { "\(Int($0.rounded()))°" } ?? "--°"
}

private struct TermWeatherView: View {
    let entry: TermHomeEntry

    var body: some View {
        VStack(spacing: 1) {
            Image(systemName: weatherSymbol(entry.home?.condition))
                .font(.system(size: 14)).phosphor()
            Text(temperatureText(entry)).font(Term.font(13, .bold)).phosphor()
        }
    }
}

// MARK: - Glucose rectangular (reads Trio's own complication data)

private struct TermGlucoseView: View {
    let entry: TrioGlucoseEntry

    private var state: ComplicationState { entry.content.state }
    private var stale: Bool {
        entry.content.isPlaceholder || entry.date.timeIntervalSince(state.date) > Double(state.staleMinutes) * 60
    }

    private var minutesAgo: String {
        guard !entry.content.isPlaceholder else { return "--" }
        return "\(max(0, Int(entry.date.timeIntervalSince(state.date) / 60)))m"
    }

    private var valueColor: Color {
        guard !stale, let value = state.glucoseValue, let limits = state.limits else { return stale ? Term.dim : Term.green }
        if value < limits.lowerBound { return Term.red }
        if value > limits.upperBound { return Term.amber }
        return Term.green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("GLU").font(Term.font(9)).phosphor(Term.dim)
                Text(state.glucose).font(Term.font(20, .bold)).phosphor(valueColor)
                Text(state.trendArrow).font(Term.font(14, .bold)).phosphor(valueColor)
                Text(state.delta).font(Term.font(11)).phosphor(Term.dim)
                Spacer(minLength: 0)
                Text(minutesAgo).font(Term.font(9)).phosphor(stale ? Term.amber : Term.dim)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            TermGlucoseGraph(state: state, lineColor: valueColor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topLeading) { bracket }
                .overlay(alignment: .bottomTrailing) { bracket.rotationEffect(.degrees(180)) }
        }
        .overlay(Scanlines())
    }

    private var bracket: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 6))
            path.addLine(to: .zero)
            path.addLine(to: CGPoint(x: 6, y: 0))
        }
        .stroke(Term.dim, lineWidth: 1)
        .frame(width: 6, height: 6)
    }
}

private struct TermGlucoseGraph: View {
    let state: ComplicationState
    let lineColor: Color

    var body: some View {
        GeometryReader { geometry in
            let points = state.history
            if points.count >= 2 {
                let band = state.inRangeBand
                let values = points.map(\.glucose)
                let low = min(values.min() ?? band.lowerBound, band.lowerBound)
                let high = max(values.max() ?? band.upperBound, band.upperBound, low + state.chartMinimumSpan)
                let end = state.date.timeIntervalSince1970
                let start = end - ComplicationState.chartWindow
                let size = geometry.size
                let x = { (t: TimeInterval) -> CGFloat in 3 + CGFloat((t - start) / (end - start)) * (size.width - 6) }
                let y = { (v: Double) -> CGFloat in 3 + CGFloat(1 - (v - low) / (high - low)) * (size.height - 6) }

                ZStack {
                    // in-range band as dashed guide lines
                    Path { path in
                        for v in [band.lowerBound, band.upperBound] {
                            path.move(to: CGPoint(x: 0, y: y(v)))
                            path.addLine(to: CGPoint(x: size.width, y: y(v)))
                        }
                    }
                    .stroke(Term.faint, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    // hour grid
                    Path { path in
                        for t in stride(from: end - 3600, to: start, by: -3600) {
                            path.move(to: CGPoint(x: x(t), y: 0))
                            path.addLine(to: CGPoint(x: x(t), y: size.height))
                        }
                    }
                    .stroke(Term.faint, style: StrokeStyle(lineWidth: 0.5, dash: [1, 2]))
                    Path { $0.addLines(points.map { CGPoint(x: x($0.timestamp), y: y($0.glucose)) }) }
                        .stroke(lineColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .shadow(color: lineColor.opacity(0.7), radius: 1.5)
                    if let last = points.last {
                        Rectangle().fill(lineColor)
                            .frame(width: 4, height: 4)
                            .position(x: x(last.timestamp), y: y(last.glucose))
                    }
                }
            } else {
                Text("> NO SIGNAL_")
                    .font(Term.font(10)).phosphor(Term.dim)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }
}

// MARK: - Badge

/// The picture comes from Assets.xcassets/TermBadge.imageset — replace
/// TermBadge.svg (or drop in a PNG and update Contents.json) to change it.
private struct TermBadgeView: View {
    var body: some View {
        Image("TermBadge")
            .resizable()
            .scaledToFit()
    }
}

// MARK: - Widgets

private struct TermHomeWidgetView: View {
    enum Kind { case solar, lock, heart, weather }

    @Environment(\.widgetFamily) private var family
    let kind: Kind
    let entry: TermHomeEntry

    var body: some View {
        content
            .widgetAccentable()
            .widgetBackground(backgroundView: Color.black)
    }

    @ViewBuilder private var content: some View {
        #if os(watchOS)
            if family == .accessoryCorner {
                corner
            } else {
                circular
            }
        #else
            circular
        #endif
    }

    @ViewBuilder private var circular: some View {
        switch kind {
        case .solar: TermSolarView(entry: entry)
        case .lock: TermLockView(entry: entry)
        case .heart: TermHeartView(entry: entry)
        case .weather: TermWeatherView(entry: entry)
        }
    }

    #if os(watchOS)
        @ViewBuilder private var corner: some View {
            switch kind {
            case .weather:
                Image(systemName: weatherSymbol(entry.home?.condition))
                    .font(.system(size: 18)).phosphor()
                    .widgetLabel { Text(temperatureText(entry)).foregroundStyle(Term.green) }
            case .heart:
                Image(systemName: "heart.fill").font(.system(size: 16)).phosphor(Term.red)
                    .widgetLabel { Text(entry.bpm.map { "\(Int($0.rounded())) BPM" } ?? "-- BPM").foregroundStyle(Term.green) }
            case .lock:
                TermLockView(entry: entry)
            case .solar:
                Image(systemName: "sun.max.fill").font(.system(size: 16)).phosphor()
                    .widgetLabel {
                        Text(entry.home?.solarW.map { String(format: "%.1f kW", max(0, $0) / 1000) } ?? "-- kW")
                            .foregroundStyle(Term.green)
                    }
            }
        }
    #endif
}

private var termHomeFamilies: [WidgetFamily] {
    #if os(watchOS)
        return [.accessoryCircular, .accessoryCorner]
    #else
        return [.accessoryCircular]
    #endif
}

struct TermSolarComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TermSolarComplication", provider: TermHomeProvider()) {
            TermHomeWidgetView(kind: .solar, entry: $0)
        }
        .configurationDisplayName("Term Solar")
        .description("Solar kW now as a ring, kWh produced today in the middle.")
        .supportedFamilies(termHomeFamilies)
    }
}

struct TermLockComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TermLockComplication", provider: TermHomeProvider()) {
            TermHomeWidgetView(kind: .lock, entry: $0)
        }
        .configurationDisplayName("Term Door Lock")
        .description("Front door lock state from Home Assistant.")
        .supportedFamilies(termHomeFamilies)
    }
}

struct TermHeartComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TermHeartComplication", provider: TermHomeProvider()) {
            TermHomeWidgetView(kind: .heart, entry: $0)
        }
        .configurationDisplayName("Term Heart Rate")
        .description("Latest heart rate from Health.")
        .supportedFamilies(termHomeFamilies)
    }
}

struct TermWeatherComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TermWeatherComplication", provider: TermHomeProvider()) {
            TermHomeWidgetView(kind: .weather, entry: $0)
        }
        .configurationDisplayName("Term Weather")
        .description("Current conditions and temperature from Home Assistant.")
        .supportedFamilies(termHomeFamilies)
    }
}

struct TermGlucoseComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TermGlucoseComplication", provider: TrioGlucoseProvider()) { entry in
            TermGlucoseView(entry: entry)
                .widgetBackground(backgroundView: Color.black)
        }
        .configurationDisplayName("Term Glucose")
        .description("Trio glucose, trend and 3-hour graph in the terminal style. For the large center slot.")
        .supportedFamilies([.accessoryRectangular])
    }
}

struct TermBadgeComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TermBadgeComplication", provider: TrioWatchComplicationProvider()) { _ in
            TermBadgeView()
                .widgetBackground(backgroundView: Color.black)
        }
        .configurationDisplayName("Term Badge")
        .description("Your badge picture.")
        .supportedFamilies(termHomeFamilies)
    }
}
