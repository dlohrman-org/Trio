import Foundation

/// Rule-based pattern finder behind the dashboard's Insights card.
///
/// Every number shown to the user comes from here, never from a language model.
/// Setting suggestions are deliberately conservative:
/// - at most a 10% change to one schedule segment,
/// - only with at least `minimumDays` days of good CGM coverage,
/// - only when the pattern repeats on enough separate days,
/// - never when the same segment shows both lows and highs,
/// - never applied automatically: the UI opens the matching editor.
enum DuoInsightEngine {
    static let windowDays = 14
    static let minimumDays = 7
    /// 5-minute CGM: 288 readings/day; 70% coverage.
    static let minimumReadingsPerDay = 200
    static let maxChange = 0.10
    static let maxSuggestions = 3

    struct Input: Sendable {
        var readings: [GlucoseReading]
        var carbs: [CarbEvent]
        var carbRatios: [ScheduleSegment]
        var basalRates: [ScheduleSegment]
        var now: Date = .init()
        var calendar: Calendar = .current
    }

    struct CarbEvent: Sendable {
        let date: Date
        let grams: Double
    }

    /// One block of a daily schedule, minutes from midnight.
    struct ScheduleSegment: Sendable, Equatable {
        let startMinute: Int
        let value: Double
    }

    struct Output: Sendable {
        var qualifyingDays = 0
        var insights: [Insight] = []
        var hasEnoughData: Bool { qualifyingDays >= DuoInsightEngine.minimumDays }
    }

    enum Kind: String, Sendable {
        case recurringLow
        case postMealLow
        case postMealHigh
        case overnightHigh
    }

    struct Insight: Sendable, Identifiable {
        var id: String { "\(kind.rawValue)-\(windowStartHour)" }
        let kind: Kind
        /// Hours of day the pattern covers, local time, end exclusive.
        let windowStartHour: Int
        let windowEndHour: Int
        /// Days (or meals) the pattern showed up on, and how many were checked.
        let hits: Int
        let checked: Int
        let suggestion: Suggestion?
    }

    enum Setting: String, Sendable {
        case basal
        case carbRatio
    }

    struct Suggestion: Sendable {
        let setting: Setting
        let segmentStartMinute: Int
        let currentValue: Double
        let suggestedValue: Double
        /// Signed fraction, e.g. -0.1.
        var change: Double { currentValue == 0 ? 0 : (suggestedValue - currentValue) / currentValue }
    }

    // MARK: - Entry point

    static func analyze(_ input: Input) -> Output {
        let calendar = input.calendar
        let start = calendar.date(byAdding: .day, value: -windowDays, to: calendar.startOfDay(for: input.now)) ?? input.now
        let readings = input.readings.filter { $0.date >= start && $0.date <= input.now }.sorted { $0.date < $1.date }
        let carbs = input.carbs.filter { $0.date >= start && $0.date <= input.now && $0.grams >= 10 }

        // whole days with good coverage
        let byDay = Dictionary(grouping: readings) { calendar.startOfDay(for: $0.date) }
        let goodDays = byDay.filter { $0.value.count >= minimumReadingsPerDay && $0.key < calendar.startOfDay(for: input.now) }
        var output = Output(qualifyingDays: goodDays.count)
        guard output.hasEnoughData else { return output }

        var found: [Insight] = []
        found += recurringLows(goodDays: goodDays, carbs: carbs, input: input)
        found += overnightHighs(goodDays: goodDays, carbs: carbs, input: input)
        found += mealPatterns(readings: readings, carbs: carbs, input: input)

        // a segment flagged both ways gets no suggestion
        var directionBySegment: [String: Set<Bool>] = [:]
        for insight in found {
            guard let s = insight.suggestion else { continue }
            directionBySegment["\(s.setting.rawValue)-\(s.segmentStartMinute)", default: []].insert(s.change > 0)
        }
        var suggestionCount = 0
        output.insights = found
            .sorted { lhs, rhs in
                // lows first, then by how consistent the pattern is
                if (lhs.kind == .recurringLow || lhs.kind == .postMealLow) != (rhs.kind == .recurringLow || rhs.kind == .postMealLow) {
                    return lhs.kind == .recurringLow || lhs.kind == .postMealLow
                }
                return Double(lhs.hits) / Double(max(lhs.checked, 1)) > Double(rhs.hits) / Double(max(rhs.checked, 1))
            }
            .map { insight in
                guard let s = insight.suggestion else { return insight }
                let conflicted = (directionBySegment["\(s.setting.rawValue)-\(s.segmentStartMinute)"]?.count ?? 0) > 1
                guard !conflicted, suggestionCount < maxSuggestions else {
                    return Insight(
                        kind: insight.kind,
                        windowStartHour: insight.windowStartHour,
                        windowEndHour: insight.windowEndHour,
                        hits: insight.hits,
                        checked: insight.checked,
                        suggestion: nil
                    )
                }
                suggestionCount += 1
                return insight
            }
        return output
    }

    // MARK: - Rules

    /// Lows (3+ readings under 70, i.e. ~15 min) in the same 3-hour block on several days.
    private static func recurringLows(
        goodDays: [Date: [GlucoseReading]],
        carbs: [CarbEvent],
        input: Input
    ) -> [Insight] {
        let calendar = input.calendar
        var insights: [Insight] = []
        for blockStart in stride(from: 0, to: 24, by: 3) {
            var hits = 0
            var mealRelated = 0
            for (_, dayReadings) in goodDays {
                let lows = dayReadings.filter {
                    let hour = calendar.component(.hour, from: $0.date)
                    return hour >= blockStart && hour < blockStart + 3 && $0.value < 70
                }
                guard lows.count >= 3, let firstLow = lows.first else { continue }
                hits += 1
                if carbs.contains(where: { $0.date <= firstLow.date && firstLow.date.timeIntervalSince($0.date) <= 4 * 3600 }) {
                    mealRelated += 1
                }
            }
            let needed = max(3, Int((Double(goodDays.count) * 0.25).rounded(.up)))
            guard hits >= needed else { continue }

            let suggestion: Suggestion?
            if mealRelated * 2 >= hits {
                // mostly after meals: a weaker carb ratio for that time
                suggestion = adjust(.carbRatio, schedule: input.carbRatios, atMinute: blockStart * 60 - 120, by: +maxChange)
            } else {
                // fasting lows: less basal in the two hours leading in
                suggestion = adjust(.basal, schedule: input.basalRates, atMinute: blockStart * 60 - 120, by: -maxChange)
            }
            insights.append(Insight(
                kind: mealRelated * 2 >= hits ? .postMealLow : .recurringLow,
                windowStartHour: blockStart,
                windowEndHour: blockStart + 3,
                hits: hits,
                checked: goodDays.count,
                suggestion: suggestion
            ))
        }
        return insights
    }

    /// Nights (00–06) averaging above 180 with no carbs after 20:00.
    private static func overnightHighs(
        goodDays: [Date: [GlucoseReading]],
        carbs: [CarbEvent],
        input: Input
    ) -> [Insight] {
        let calendar = input.calendar
        var checked = 0
        var hits = 0
        var anyLow = false
        for (day, dayReadings) in goodDays {
            let lateCarbStart = day.addingTimeInterval(-4 * 3600)
            let night = dayReadings.filter { calendar.component(.hour, from: $0.date) < 6 }
            guard night.count >= 50,
                  !carbs.contains(where: { $0.date >= lateCarbStart && $0.date < day.addingTimeInterval(6 * 3600) })
            else { continue }
            checked += 1
            if night.contains(where: { $0.value < 70 }) { anyLow = true }
            let mean = Double(night.reduce(0) { $0 + $1.value }) / Double(night.count)
            if mean > 180 { hits += 1 }
        }
        guard checked >= minimumDays, Double(hits) >= Double(checked) * 0.6 else { return [] }
        let suggestion = anyLow ? nil : adjust(.basal, schedule: input.basalRates, atMinute: 0, by: +maxChange)
        return [Insight(kind: .overnightHigh, windowStartHour: 0, windowEndHour: 6, hits: hits, checked: checked, suggestion: suggestion)]
    }

    /// Breakfast / lunch / dinner: highs or lows in the 4 hours after carbs.
    private static func mealPatterns(readings: [GlucoseReading], carbs: [CarbEvent], input: Input) -> [Insight] {
        let calendar = input.calendar
        let windows: [(Int, Int)] = [(5, 10), (10, 15), (16, 21)]
        var insights: [Insight] = []

        for (startHour, endHour) in windows {
            let meals = carbs.filter {
                let hour = calendar.component(.hour, from: $0.date)
                return hour >= startHour && hour < endHour
            }
            var checked = 0
            var highs = 0
            var lows = 0
            var mealMinutes: [Int] = []
            for meal in meals {
                // skip meals stacked on another within 3 h; their effects overlap
                if carbs.contains(where: { $0.date > meal.date && $0.date.timeIntervalSince(meal.date) < 3 * 3600 }) { continue }
                let after = readings.filter { $0.date >= meal.date && $0.date.timeIntervalSince(meal.date) <= 4 * 3600 }
                guard after.count >= 36 else { continue } // ~75% of 4 h
                checked += 1
                mealMinutes.append(calendar.component(.hour, from: meal.date) * 60 + calendar.component(.minute, from: meal.date))
                let firstThree = after.filter { $0.date.timeIntervalSince(meal.date) <= 3 * 3600 }
                let peak = firstThree.map(\.value).max() ?? 0
                let atThree = firstThree.last?.value ?? 0
                if after.filter({ $0.value < 70 }).count >= 3 {
                    lows += 1
                } else if peak > 250 || atThree > 180 {
                    highs += 1
                }
            }
            guard checked >= 5 else { continue }
            let mealMinute = mealMinutes.sorted()[mealMinutes.count / 2]

            if lows >= 3, Double(lows) >= Double(checked) * 0.3 {
                insights.append(Insight(
                    kind: .postMealLow,
                    windowStartHour: startHour,
                    windowEndHour: endHour,
                    hits: lows,
                    checked: checked,
                    suggestion: adjust(.carbRatio, schedule: input.carbRatios, atMinute: mealMinute, by: +maxChange)
                ))
            } else if lows == 0, Double(highs) >= Double(checked) * 0.6 {
                insights.append(Insight(
                    kind: .postMealHigh,
                    windowStartHour: startHour,
                    windowEndHour: endHour,
                    hits: highs,
                    checked: checked,
                    // a smaller ratio means more insulin per gram
                    suggestion: adjust(.carbRatio, schedule: input.carbRatios, atMinute: mealMinute, by: -maxChange)
                ))
            }
        }
        return insights
    }

    // MARK: - Helpers

    /// The segment active at `minute` (wrapping past midnight) changed by `fraction`, rounded sensibly.
    static func adjust(_ setting: Setting, schedule: [ScheduleSegment], atMinute minute: Int, by fraction: Double) -> Suggestion? {
        guard let segment = activeSegment(in: schedule, atMinute: minute), segment.value > 0 else { return nil }
        let clamped = max(-maxChange, min(maxChange, fraction))
        let raw = segment.value * (1 + clamped)
        let step = setting == .basal ? (segment.value < 1 ? 0.025 : 0.05) : (segment.value >= 10 ? 1 : 0.5)
        // round toward the current value so the change never exceeds the cap
        let steps = raw / step
        let suggested = (clamped > 0 ? steps.rounded(.down) : steps.rounded(.up)) * step
        // too small to express in the pump's/editor's increments: no suggestion
        guard suggested > 0, abs(suggested - segment.value) > step / 2,
              abs(suggested - segment.value) / segment.value <= maxChange + 1e-9
        else { return nil }
        return Suggestion(setting: setting, segmentStartMinute: segment.startMinute, currentValue: segment.value, suggestedValue: suggested)
    }

    static func activeSegment(in schedule: [ScheduleSegment], atMinute minute: Int) -> ScheduleSegment? {
        let sorted = schedule.sorted { $0.startMinute < $1.startMinute }
        guard !sorted.isEmpty else { return nil }
        let wrapped = ((minute % 1440) + 1440) % 1440
        return sorted.last { $0.startMinute <= wrapped } ?? sorted.last
    }
}
