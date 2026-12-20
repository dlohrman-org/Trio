import SwiftUI
import WidgetKit

// MARK: - Theme

/// Original green-phosphor terminal look shared by every "Term" complication:
/// chunky monospace type, reverse-video tags, segmented tick rings, scanlines and glow.
enum Term {
    static let green = Color(red: 0.40, green: 1.0, blue: 0.42)
    static let dim = Color(red: 0.40, green: 1.0, blue: 0.42).opacity(0.55)
    static let faint = Color(red: 0.40, green: 1.0, blue: 0.42).opacity(0.18)
    static let amber = Color(red: 1.0, green: 0.74, blue: 0.25)
    static let red = Color(red: 1.0, green: 0.38, blue: 0.32)

    static func font(_ size: CGFloat, _ weight: Font.Weight = .bold) -> Font {
        .system(size: size, weight: weight, design: .monospaced).monospacedDigit()
    }
}

private extension View {
    /// Tight halo plus a wider bloom, like a phosphor dot on an old tube.
    func phosphor(_ color: Color = Term.green) -> some View {
        foregroundStyle(color)
            .shadow(color: color.opacity(0.75), radius: 0.8)
            .shadow(color: color.opacity(0.35), radius: 3)
    }

    /// Scanlines and a dark edge over the whole complication.
    func crt() -> some View {
        overlay(CRTOverlay())
    }
}

/// Reverse-video label: a lit block with the letters cut out of it.
private struct Tag: View {
    let text: String
    var color: Color = Term.green
    var size: CGFloat = 8

    var body: some View {
        Text(text)
            .font(Term.font(size, .heavy))
            .kerning(0.5)
            .padding(.horizontal, 2)
            .foregroundStyle(Color.clear)
            .background(color)
            .overlay(
                Text(text)
                    .font(Term.font(size, .heavy))
                    .kerning(0.5)
                    .blendMode(.destinationOut)
            )
            .compositingGroup()
            .shadow(color: color.opacity(0.5), radius: 1.5)
            .lineLimit(1)
            .fixedSize()
    }
}

/// Thin horizontal lines and a darkened rim, like a curved CRT face.
private struct CRTOverlay: View {
    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                Canvas { context, canvasSize in
                    var y: CGFloat = 0
                    while y < canvasSize.height {
                        context.fill(
                            Path(CGRect(x: 0, y: y, width: canvasSize.width, height: 0.6)),
                            with: .color(.black.opacity(0.35))
                        )
                        y += 2
                    }
                }
                RadialGradient(
                    colors: [Color.clear, Color.black.opacity(0.4)],
                    center: .center,
                    startRadius: min(size.width, size.height) * 0.35,
                    endRadius: max(size.width, size.height) * 0.75
                )
            }
        }
        .allowsHitTesting(false)
    }
}

/// A ring of short blocky segments, lit from twelve o'clock clockwise.
private struct TickRing: View {
    let fraction: Double
    var count: Int = 30
    var color: Color = Term.green

    private func ticks(_ range: Range<Int>, in size: CGSize) -> Path {
        Path { path in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2
            for index in range {
                let angle = Double(index) / Double(count) * 2 * Double.pi - Double.pi / 2
                let dx = CGFloat(cos(angle))
                let dy = CGFloat(sin(angle))
                path.move(to: CGPoint(x: center.x + dx * (radius - 1), y: center.y + dy * (radius - 1)))
                path.addLine(to: CGPoint(x: center.x + dx * radius * 0.8, y: center.y + dy * radius * 0.8))
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let lit = max(0, min(count, Int((fraction * Double(count)).rounded())))
            ZStack {
                ticks(lit ..< count, in: geometry.size)
                    .stroke(Term.faint, style: StrokeStyle(lineWidth: 2.4, lineCap: .butt))
                ticks(0 ..< lit, in: geometry.size)
                    .stroke(color, style: StrokeStyle(lineWidth: 2.4, lineCap: .butt))
                    .shadow(color: color.opacity(0.6), radius: 1.5)
            }
        }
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
            TickRing(fraction: min(1, (kw ?? 0) / TerminalEntities.solarPeakKW))
            VStack(spacing: 0) {
                Tag(text: "PV", size: 7)
                Text(kw.map { String(format: "%.1f", $0) } ?? "--")
                    .font(Term.font(14, .heavy)).phosphor()
                Text(entry.home?.solarKWh.map { String(format: "%.0fKWH", $0) } ?? "KWH")
                    .font(Term.font(6.5)).phosphor(Term.dim)
            }
            .minimumScaleFactor(0.6)
            .padding(6)
        }
        .padding(1)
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
        default: return "????"
        }
    }

    var body: some View {
        ZStack {
            TickRing(fraction: state == "locked" ? 1 : 0.5, count: 16, color: color)
            VStack(spacing: 1) {
                Image(systemName: state == "locked" ? "lock.fill" : "lock.open.fill")
                    .font(.system(size: 13, weight: .heavy)).phosphor(color)
                Tag(text: label, color: color, size: 7.5)
            }
            .minimumScaleFactor(0.6)
        }
        .padding(1)
    }
}

private struct TermHeartView: View {
    let entry: TermHomeEntry

    var body: some View {
        ZStack {
            TickRing(fraction: min(1, (entry.bpm ?? 0) / 180), count: 24)
            VStack(spacing: 0) {
                Image(systemName: "heart.fill").font(.system(size: 9, weight: .heavy)).phosphor(Term.red)
                Text(entry.bpm.map { String(Int($0.rounded())) } ?? "--")
                    .font(Term.font(15, .heavy)).phosphor()
                Text("BPM").font(Term.font(6.5)).kerning(1).phosphor(Term.dim)
            }
            .minimumScaleFactor(0.6)
            .padding(6)
        }
        .padding(1)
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

    /// Ring reads 40° (empty) to 100° (full).
    private var fraction: Double {
        guard let t = entry.home?.temperature else { return 0 }
        return min(1, max(0, (t - 40) / 60))
    }

    var body: some View {
        ZStack {
            TickRing(fraction: fraction, count: 24)
            VStack(spacing: 1) {
                Image(systemName: weatherSymbol(entry.home?.condition))
                    .font(.system(size: 12, weight: .bold)).phosphor()
                Text(temperatureText(entry)).font(Term.font(13, .heavy)).phosphor()
            }
            .minimumScaleFactor(0.6)
            .padding(6)
        }
        .padding(1)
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
        return "\(max(0, Int(entry.date.timeIntervalSince(state.date) / 60)))M"
    }

    private var valueColor: Color {
        guard !stale, let value = state.glucoseValue, let limits = state.limits else { return stale ? Term.dim : Term.green }
        if value < limits.lowerBound { return Term.red }
        if value > limits.upperBound { return Term.amber }
        return Term.green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .center, spacing: 3) {
                Tag(text: "BG", color: valueColor, size: 8)
                Text(">").font(Term.font(10, .heavy)).phosphor(Term.dim)
                Text(state.glucose).font(Term.font(19, .heavy)).phosphor(valueColor)
                Text(state.trendArrow).font(Term.font(13, .heavy)).phosphor(valueColor)
                Text(state.delta).font(Term.font(10)).phosphor(Term.dim)
                Spacer(minLength: 0)
                Text(minutesAgo).font(Term.font(8.5)).phosphor(stale ? Term.amber : Term.dim)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            TermGlucoseGraph(state: state, lineColor: valueColor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topLeading) { bracket }
                .overlay(alignment: .topTrailing) { bracket.rotationEffect(.degrees(90)) }
                .overlay(alignment: .bottomTrailing) { bracket.rotationEffect(.degrees(180)) }
                .overlay(alignment: .bottomLeading) { bracket.rotationEffect(.degrees(270)) }
        }
        .crt()
    }

    private var bracket: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 5))
            path.addLine(to: .zero)
            path.addLine(to: CGPoint(x: 5, y: 0))
        }
        .stroke(Term.dim, lineWidth: 1)
        .frame(width: 5, height: 5)
    }
}

/// Stepped trace with a lit pixel at every reading, like a chart recorder on a tube screen.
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
                let x = { (t: TimeInterval) -> CGFloat in 4 + CGFloat((t - start) / (end - start)) * (size.width - 8) }
                let y = { (v: Double) -> CGFloat in 4 + CGFloat(1 - (v - low) / (high - low)) * (size.height - 8) }
                let plotted = points.map { CGPoint(x: x($0.timestamp), y: y($0.glucose)) }

                ZStack {
                    // in-range band as dotted guide lines
                    Path { path in
                        for v in [band.lowerBound, band.upperBound] {
                            path.move(to: CGPoint(x: 0, y: y(v)))
                            path.addLine(to: CGPoint(x: size.width, y: y(v)))
                        }
                    }
                    .stroke(Term.dim.opacity(0.6), style: StrokeStyle(lineWidth: 0.8, dash: [1, 2]))
                    // hour grid
                    Path { path in
                        for t in stride(from: end - 3600, to: start, by: -3600) {
                            path.move(to: CGPoint(x: x(t), y: 0))
                            path.addLine(to: CGPoint(x: x(t), y: size.height))
                        }
                    }
                    .stroke(Term.faint, style: StrokeStyle(lineWidth: 0.5, dash: [1, 2]))
                    // stepped trace
                    Path { path in
                        guard let first = plotted.first else { return }
                        path.move(to: first)
                        var previous = first
                        for point in plotted.dropFirst() {
                            path.addLine(to: CGPoint(x: point.x, y: previous.y))
                            path.addLine(to: point)
                            previous = point
                        }
                    }
                    .stroke(lineColor.opacity(0.55), style: StrokeStyle(lineWidth: 1, lineCap: .square, lineJoin: .miter))
                    // pixel dots
                    Path { path in
                        for point in plotted {
                            path.addRect(CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2))
                        }
                    }
                    .fill(lineColor)
                    .shadow(color: lineColor.opacity(0.7), radius: 1.5)
                    if let last = plotted.last {
                        Rectangle().fill(lineColor)
                            .frame(width: 4, height: 6)
                            .position(x: last.x, y: last.y)
                            .shadow(color: lineColor.opacity(0.8), radius: 2)
                    }
                }
            } else {
                HStack(spacing: 2) {
                    Text("> NO SIGNAL").font(Term.font(10)).phosphor(Term.dim)
                    Rectangle().fill(Term.dim).frame(width: 5, height: 9)
                }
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
            .shadow(color: Term.green.opacity(0.5), radius: 2)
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
                circular.crt()
            }
        #else
            circular.crt()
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
                    .font(.system(size: 18, weight: .bold)).phosphor()
                    .widgetLabel { Text(temperatureText(entry)).font(Term.font(12)).foregroundStyle(Term.green) }
            case .heart:
                Image(systemName: "heart.fill").font(.system(size: 16, weight: .heavy)).phosphor(Term.red)
                    .widgetLabel {
                        Text(entry.bpm.map { "\(Int($0.rounded())) BPM" } ?? "-- BPM")
                            .font(Term.font(12)).foregroundStyle(Term.green)
                    }
            case .lock:
                TermLockView(entry: entry)
            case .solar:
                Image(systemName: "sun.max.fill").font(.system(size: 16, weight: .bold)).phosphor()
                    .widgetLabel {
                        Text(entry.home?.solarW.map { String(format: "%.1f KW", max(0, $0) / 1000) } ?? "-- KW")
                            .font(Term.font(12)).foregroundStyle(Term.green)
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
        .description("Solar kW now as a segmented ring, kWh produced today in the middle.")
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
        .description("Trio glucose with trend and a stepped 3-hour trace in the terminal style. For the large center slot.")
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
        .description("The terminal mascot badge.")
        .supportedFamilies(termHomeFamilies)
    }
}
