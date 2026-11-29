import Foundation

/// Reviews every Trio dosing setting against the last 14 days and recommends a
/// specific value where the data supports one. Nothing here changes a setting:
/// the dashboard shows each review with its evidence and a link to the editor.
///
/// Rules shared by every review:
/// - one step per setting (schedules ±10%, limits one documented increment),
/// - "more insulin" reviews are held back while time low is over 4% or time
///   under 54 is over 1% (lows first),
/// - each review shows the counts it was based on.
enum DuoSettingsAdvisor {
    // MARK: - Input

    struct Determination: Sendable {
        let date: Date
        let glucose: Double?
        let iob: Double?
        let cob: Double
        let insulinReq: Double?
        let sensitivityRatio: Double?
        let rate: Double?
        let scheduledBasal: Double?
        let smb: Double
        let enacted: Bool
        let eventualBG: Double?
        let maxIOBLimited: Bool
        let smbCapped: Bool
    }

    struct Bolus: Sendable {
        let date: Date
        let amount: Double
        let isSMB: Bool
    }

    typealias Segment = DuoInsightEngine.ScheduleSegment

    struct Settings: Sendable {
        var basal: [Segment] = []
        var carbRatio: [Segment] = []
        /// mg/dL per U
        var isf: [Segment] = []
        /// mg/dL (low end of each target)
        var target: [Segment] = []
        var maxIOB = 0.0
        var maxSMBMinutes = 30.0
        var maxUAMMinutes = 30.0
        var smbDeliveryRatio = 0.5
        var autosensMax = 1.2
        var autosensMin = 0.7
        var dynamicISF = false
        var sigmoid = false
        var adjustmentFactor = 0.8
        var adjustmentFactorSigmoid = 0.5
        var enableUAM = false
        var enableSMBWithCOB = false
        var enableSMBAlways = false
        var enableSMBHighBG = false
        var smbHighBGTarget = 110.0
        var highTempTargetRaisesSensitivity = false
        var halfBasalExerciseTarget = 160.0
        var threshold = 60.0
        var maxCOB = 120.0
        var insulinPeakTime = 75.0
        var useCustomPeakTime = false
        var min5mCarbImpact = 8.0
        var maxMealAbsorptionTime = 6.0
        var smbInterval = 3.0
        var currentBasalSafetyMultiplier = 4.0
        var maxDailySafetyMultiplier = 3.0
    }

    struct Input: Sendable {
        var readings: [GlucoseReading]
        var carbs: [DuoInsightEngine.CarbEvent]
        var determinations: [Determination]
        var boluses: [Bolus]
        var settings: Settings
        var health: DuoHealthContext
        var units: GlucoseUnits = .mgdL
        var now = Date()
        var calendar = Calendar.current
    }

    // MARK: - Output

    enum Group: String, Sendable, CaseIterable {
        case schedules
        case limits
        case features
        case unchanged

        var title: String {
            switch self {
            case .schedules: return String(localized: "Schedules")
            case .limits: return String(localized: "Loop limits")
            case .features: return String(localized: "Features")
            case .unchanged: return String(localized: "Reviewed, no change")
            }
        }
    }

    enum Verdict: Sendable, Equatable {
        case change
        case keep
        case heldForLows
        case needsData
        case notInUse
    }

    /// Where the editor for a setting lives.
    enum Destination: Sendable {
        case basal, carbRatio, isf, targets, unitsAndLimits, smb, autosens, dynamicISF, algorithmAdvanced, targetBehavior, meal
    }

    struct Review: Sendable, Identifiable {
        let id: String
        let group: Group
        let name: String
        let current: String
        let suggested: String?
        let verdict: Verdict
        let evidence: String
        let destination: Destination
    }

    struct LifeFactor: Sendable, Identifiable {
        var id: String { title }
        let title: String
        let icon: String
        let finding: String
    }

    struct Output: Sendable {
        var reviews: [Review] = []
        var lifeFactors: [LifeFactor] = []
        var lowGuardActive = false
        var days = 0
    }

    // MARK: - Analysis context

    private struct Context {
        let input: Input
        let readings: [GlucoseReading]
        let dets: [Determination]
        let carbs: [DuoInsightEngine.CarbEvent]
        let smbs: [Bolus]
        let mealBoluses: [Bolus]
        let belowPct: Double
        let veryLowPct: Double
        let abovePct: Double
        let lowGuard: Bool
        let days: Int

        var calendar: Calendar { input.calendar }
        var s: Settings { input.settings }

        func minuteOfDay(_ date: Date) -> Int {
            calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        }

        func isFasting(_ date: Date, cob: Double = 0) -> Bool {
            cob <= 0 && !carbs.contains { $0.date <= date && date.timeIntervalSince($0.date) < 4 * 3600 }
        }

        func window(from start: Date, to end: Date) -> [GlucoseReading] {
            // readings are sorted; binary search the start
            var low = 0
            var high = readings.count
            while low < high {
                let mid = (low + high) / 2
                if readings[mid].date < start { low = mid + 1 } else { high = mid }
            }
            var result: [GlucoseReading] = []
            var index = low
            while index < readings.count, readings[index].date <= end {
                result.append(readings[index])
                index += 1
            }
            return result
        }

        func hasLow(from start: Date, to end: Date) -> Bool {
            window(from: start, to: end).filter { $0.value < 70 }.count >= 3
        }

        func glucose(near date: Date) -> Double? {
            window(from: date.addingTimeInterval(-7.5 * 60), to: date.addingTimeInterval(7.5 * 60))
                .min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
                .map { Double($0.value) }
        }

        func segmentIndex(_ schedule: [Segment], minute: Int) -> Int? {
            let sorted = schedule.sorted { $0.startMinute < $1.startMinute }
            guard !sorted.isEmpty else { return nil }
            return sorted.lastIndex { $0.startMinute <= minute } ?? sorted.count - 1
        }

        func segmentLabel(_ schedule: [Segment], index: Int) -> String {
            let sorted = schedule.sorted { $0.startMinute < $1.startMinute }
            let start = sorted[index].startMinute
            let end = index + 1 < sorted.count ? sorted[index + 1].startMinute : 1440
            return "\(DuoDashboardText.minuteLabel(start))–\(DuoDashboardText.minuteLabel(end % 1440))"
        }

        func distinctDays(_ dates: [Date]) -> Int {
            Set(dates.map { calendar.startOfDay(for: $0) }).count
        }

        /// One date per `spacing`, so a single long episode counts once.
        func episodes(_ dates: [Date], spacing: TimeInterval) -> [Date] {
            var result: [Date] = []
            for date in dates.sorted() where result.last.map({ date.timeIntervalSince($0) >= spacing }) ?? true {
                result.append(date)
            }
            return result
        }
    }

    // MARK: - Entry point

    static func analyze(_ input: Input) -> Output {
        let calendar = input.calendar
        let start = calendar.date(byAdding: .day, value: -DuoInsightEngine.windowDays, to: input.now) ?? input.now
        let readings = input.readings.filter { $0.date >= start }.sorted { $0.date < $1.date }
        var output = Output()
        guard readings.count >= 288 else {
            output.reviews = [Review(
                id: "data",
                group: .schedules,
                name: String(localized: "All settings"),
                current: "",
                suggested: nil,
                verdict: .needsData,
                evidence: String(localized: "Recommendations need at least a day of CGM data; more days give more of them."),
                destination: .basal
            )]
            return output
        }

        let total = Double(readings.count)
        let below = Double(readings.filter { $0.value < 70 }.count) / total * 100
        let veryLow = Double(readings.filter { $0.value < 54 }.count) / total * 100
        let above = Double(readings.filter { $0.value > 180 }.count) / total * 100
        let boluses = input.boluses.filter { $0.date >= start }
        let ctx = Context(
            input: input,
            readings: readings,
            dets: input.determinations.filter { $0.date >= start }.sorted { $0.date < $1.date },
            carbs: input.carbs.filter { $0.date >= start && $0.grams >= 10 },
            smbs: boluses.filter(\.isSMB),
            mealBoluses: boluses.filter { !$0.isSMB },
            belowPct: below,
            veryLowPct: veryLow,
            abovePct: above,
            lowGuard: below > 4 || veryLow > 1,
            days: Set(readings.map { calendar.startOfDay(for: $0.date) }).count
        )
        output.lowGuardActive = ctx.lowGuard
        output.days = ctx.days

        var reviews: [Review] = []
        reviews += basalReviews(ctx)
        reviews += carbRatioReviews(ctx)
        reviews += isfReviews(ctx)
        reviews += targetReviews(ctx)
        reviews.append(maxIOBReview(ctx))
        reviews += smbMinuteReviews(ctx)
        reviews.append(smbRatioReview(ctx))
        reviews += autosensReviews(ctx)
        reviews.append(dynamicISFReview(ctx))
        reviews.append(uamReview(ctx))
        reviews.append(smbWithCOBReview(ctx))
        reviews.append(smbHighBGReview(ctx))
        reviews.append(exerciseReview(ctx))
        reviews.append(thresholdReview(ctx))
        reviews.append(maxCOBReview(ctx))
        reviews += unchangedReviews(ctx)

        // settings with no supported change move to the "reviewed" group
        output.reviews = reviews.map { review in
            guard review.verdict != .change, review.group != .unchanged else { return review }
            return Review(
                id: review.id,
                group: review.verdict == .heldForLows ? review.group : .unchanged,
                name: review.name,
                current: review.current,
                suggested: review.suggested,
                verdict: review.verdict,
                evidence: review.evidence,
                destination: review.destination
            )
        }
        output.lifeFactors = lifeFactors(ctx)
        return output
    }

    // MARK: - Helpers for building reviews

    private static func held(_ ctx: Context) -> String {
        String(
            localized: "Held back: time low is \(ctx.belowPct.formatted(.number.precision(.fractionLength(1))))% (goal under 4%) and under 54 is \(ctx.veryLowPct.formatted(.number.precision(.fractionLength(1))))% (goal under 1%). Lows come first."
        )
    }

    /// Change review, or a held review if it adds insulin while the low guard is on.
    private static func review(
        _ ctx: Context,
        id: String,
        group: Group,
        name: String,
        current: String,
        suggested: String,
        moreInsulin: Bool,
        evidence: String,
        destination: Destination
    ) -> Review {
        if moreInsulin, ctx.lowGuard {
            return Review(
                id: id,
                group: group,
                name: name,
                current: current,
                suggested: suggested,
                verdict: .heldForLows,
                evidence: evidence + " " + held(ctx),
                destination: destination
            )
        }
        return Review(
            id: id,
            group: group,
            name: name,
            current: current,
            suggested: suggested,
            verdict: .change,
            evidence: evidence,
            destination: destination
        )
    }

    private static func keep(
        id: String,
        group: Group,
        name: String,
        current: String,
        evidence: String,
        destination: Destination,
        verdict: Verdict = .keep
    ) -> Review {
        Review(id: id, group: group, name: name, current: current, suggested: nil, verdict: verdict, evidence: evidence, destination: destination)
    }

    private static func fmt(_ value: Double, _ digits: ClosedRange<Int> = 0 ... 2) -> String {
        value.formatted(.number.precision(.fractionLength(digits)))
    }

    private static func pct(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    private static func glucoseText(_ mgdl: Double, _ ctx: Context) -> String {
        Int(mgdl.rounded()).formatted(withUnits: ctx.input.units)
    }

    // MARK: - Basal

    private static func basalReviews(_ ctx: Context) -> [Review] {
        let schedule = ctx.s.basal.sorted { $0.startMinute < $1.startMinute }
        guard !schedule.isEmpty else {
            return [keep(id: "basal", group: .schedules, name: String(localized: "Basal rates"), current: "–", evidence: String(localized: "No basal schedule found."), destination: .basal, verdict: .needsData)]
        }
        var delivered = [Double](repeating: 0, count: schedule.count)
        var scheduled = [Double](repeating: 0, count: schedule.count)
        var dates = [[Date]](repeating: [], count: schedule.count)
        var lowDates = [[Date]](repeating: [], count: schedule.count)

        for det in ctx.dets {
            guard let sched = det.scheduledBasal, sched > 0, ctx.isFasting(det.date, cob: det.cob),
                  let index = ctx.segmentIndex(schedule, minute: ctx.minuteOfDay(det.date)) else { continue }
            let rate = det.rate ?? sched
            delivered[index] += rate + (det.enacted ? det.smb * 12 : 0)
            scheduled[index] += sched
            dates[index].append(det.date)
            if let bg = det.glucose, bg < 70 { lowDates[index].append(det.date) }
        }

        var reviews: [Review] = []
        var summary: [String] = []
        for (index, segment) in schedule.enumerated() {
            let label = ctx.segmentLabel(schedule, index: index)
            let hours = Double(dates[index].count) / 12
            let days = ctx.distinctDays(dates[index])
            guard days >= 5, hours >= 6, scheduled[index] > 0 else { continue }
            let ratio = delivered[index] / scheduled[index]
            // two or more separate fasting lows on different days
            let lowEpisodes = ctx.episodes(lowDates[index], spacing: 2 * 3600)
            let lowsInSegment = lowEpisodes.count >= 2 && ctx.distinctDays(lowEpisodes) >= 2
            let current = "\(fmt(segment.value, 2 ... 3)) U/h"
            let basis = String(localized: "Fasting \(label), the loop delivered \(pct(ratio)) of scheduled basal (\(days) days, \(Int(hours)) h).")

            if ratio >= 1.2, !lowsInSegment,
               let s = DuoInsightEngine.adjust(.basal, schedule: schedule, atMinute: segment.startMinute, by: 0.10)
            {
                reviews.append(review(ctx, id: "basal-\(segment.startMinute)", group: .schedules,
                                      name: String(localized: "Basal \(label)"), current: current,
                                      suggested: "\(fmt(s.suggestedValue, 2 ... 3)) U/h (+10%)", moreInsulin: true,
                                      evidence: basis + " " + String(localized: "It keeps adding insulin here, so the schedule is likely low."),
                                      destination: .basal))
            } else if ratio <= 0.8 || (lowsInSegment && ratio < 1),
                      let s = DuoInsightEngine.adjust(.basal, schedule: schedule, atMinute: segment.startMinute, by: -0.10)
            {
                reviews.append(review(ctx, id: "basal-\(segment.startMinute)", group: .schedules,
                                      name: String(localized: "Basal \(label)"), current: current,
                                      suggested: "\(fmt(s.suggestedValue, 2 ... 3)) U/h (−10%)", moreInsulin: false,
                                      evidence: basis + " " + String(localized: "It keeps cutting basal here\(lowsInSegment ? " and lows occur" : ""), so the schedule is likely high."),
                                      destination: .basal))
            } else {
                summary.append("\(label): \(pct(ratio))")
            }
        }
        if reviews.isEmpty {
            reviews.append(keep(
                id: "basal", group: .schedules, name: String(localized: "Basal rates"),
                current: String(localized: "\(schedule.count) segments"),
                evidence: summary.isEmpty
                    ? String(localized: "Not enough fasting time per segment yet (need 5 days and 6 h each).")
                    : String(localized: "Fasting delivery vs schedule is within 80–120% everywhere: \(summary.joined(separator: ", "))."),
                destination: .basal, verdict: summary.isEmpty ? .needsData : .keep
            ))
        }
        return reviews
    }

    // MARK: - Carb ratio

    private struct MealOutcome {
        let date: Date
        let high: Bool
        let low: Bool
        let loopExtraFraction: Double?
    }

    private static func mealOutcomes(_ ctx: Context) -> [MealOutcome] {
        ctx.carbs.compactMap { meal in
            if ctx.carbs.contains(where: { $0.date > meal.date && $0.date.timeIntervalSince(meal.date) < 3 * 3600 }) { return nil }
            let after = ctx.window(from: meal.date, to: meal.date.addingTimeInterval(4 * 3600))
            guard after.count >= 36 else { return nil }
            let firstThree = after.filter { $0.date.timeIntervalSince(meal.date) <= 3 * 3600 }
            let low = after.filter { $0.value < 70 }.count >= 3
            let high = !low && ((firstThree.map(\.value).max() ?? 0) > 250 || (firstThree.last?.value ?? 0) > 180)

            let bolus = ctx.mealBoluses
                .filter { abs($0.date.timeIntervalSince(meal.date)) <= 20 * 60 }
                .reduce(0) { $0 + $1.amount }
            let window = ctx.dets.filter { $0.date >= meal.date && $0.date.timeIntervalSince(meal.date) <= 3 * 3600 }
            let extraTemp = window.reduce(0.0) { sum, det in
                guard let sched = det.scheduledBasal, let rate = det.rate else { return sum }
                return sum + max(0, rate - sched) / 12
            }
            let extraSMB = ctx.smbs
                .filter { $0.date >= meal.date && $0.date.timeIntervalSince(meal.date) <= 3 * 3600 }
                .reduce(0) { $0 + $1.amount }
            let extra = bolus > 0.3 ? (extraTemp + extraSMB) / bolus : nil
            return MealOutcome(date: meal.date, high: high, low: low, loopExtraFraction: extra)
        }
    }

    private static func carbRatioReviews(_ ctx: Context) -> [Review] {
        let schedule = ctx.s.carbRatio.sorted { $0.startMinute < $1.startMinute }
        guard !schedule.isEmpty else {
            return [keep(id: "cr", group: .schedules, name: String(localized: "Carb ratios"), current: "–", evidence: String(localized: "No carb ratio schedule found."), destination: .carbRatio, verdict: .needsData)]
        }
        let outcomes = mealOutcomes(ctx)
        var reviews: [Review] = []
        var summary: [String] = []
        for (index, segment) in schedule.enumerated() {
            let label = ctx.segmentLabel(schedule, index: index)
            let meals = outcomes.filter { ctx.segmentIndex(schedule, minute: ctx.minuteOfDay($0.date)) == index }
            guard meals.count >= 5 else { continue }
            let lows = meals.filter(\.low).count
            let highs = meals.filter(\.high).count
            let extra = median(meals.compactMap(\.loopExtraFraction))
            let current = "1:\(fmt(segment.value, 0 ... 1)) g/U"
            var basis = String(localized: "\(meals.count) meals \(label): \(highs) went high, \(lows) went low within 4 h.")
            if let extra { basis += " " + String(localized: "The loop added a median \(pct(extra)) on top of the meal bolus.") }

            if lows >= 3, Double(lows) >= Double(meals.count) * 0.3,
               let s = DuoInsightEngine.adjust(.carbRatio, schedule: schedule, atMinute: segment.startMinute, by: 0.10)
            {
                reviews.append(review(ctx, id: "cr-\(segment.startMinute)", group: .schedules, name: String(localized: "Carb ratio \(label)"),
                                      current: current, suggested: "1:\(fmt(s.suggestedValue, 0 ... 1)) g/U (+10%, less insulin)",
                                      moreInsulin: false, evidence: basis, destination: .carbRatio))
            } else if lows == 0, Double(highs) >= Double(meals.count) * 0.6 || (extra ?? 0) >= 0.3,
                      let s = DuoInsightEngine.adjust(.carbRatio, schedule: schedule, atMinute: segment.startMinute, by: -0.10)
            {
                reviews.append(review(ctx, id: "cr-\(segment.startMinute)", group: .schedules, name: String(localized: "Carb ratio \(label)"),
                                      current: current, suggested: "1:\(fmt(s.suggestedValue, 0 ... 1)) g/U (−10%, more insulin)",
                                      moreInsulin: true, evidence: basis, destination: .carbRatio))
            } else {
                summary.append("\(label): \(highs)/\(meals.count) high, \(lows) low")
            }
        }
        if reviews.isEmpty {
            reviews.append(keep(
                id: "cr", group: .schedules, name: String(localized: "Carb ratios"),
                current: schedule.map { "1:\(fmt($0.value, 0 ... 1))" }.joined(separator: ", "),
                evidence: summary.isEmpty
                    ? String(localized: "Need at least 5 logged meals per ratio segment (meals within 3 h of another are skipped).")
                    : String(localized: "Meal outcomes don't point one way: \(summary.joined(separator: "; "))."),
                destination: .carbRatio, verdict: summary.isEmpty ? .needsData : .keep
            ))
        }
        return reviews
    }

    // MARK: - ISF

    private struct Correction {
        let date: Date
        let miss: Double
        let low: Bool
    }

    private static func corrections(_ ctx: Context) -> [Correction] {
        let candidates = ctx.dets.filter {
            ($0.glucose ?? 0) >= 180 && ($0.insulinReq ?? 0) > 0 && $0.eventualBG != nil && ctx.isFasting($0.date, cob: $0.cob)
        }
        let starts = Set(ctx.episodes(candidates.map(\.date), spacing: 3 * 3600))
        return candidates.compactMap { det in
            guard starts.contains(det.date), let eventual = det.eventualBG,
                  let later = ctx.glucose(near: det.date.addingTimeInterval(3 * 3600)) else { return nil }
            return Correction(
                date: det.date,
                miss: later - eventual,
                low: ctx.hasLow(from: det.date, to: det.date.addingTimeInterval(4 * 3600))
            )
        }
    }

    private static func isfReviews(_ ctx: Context) -> [Review] {
        let schedule = ctx.s.isf.sorted { $0.startMinute < $1.startMinute }
        guard !schedule.isEmpty else {
            return [keep(id: "isf", group: .schedules, name: String(localized: "Insulin sensitivity (ISF)"), current: "–", evidence: String(localized: "No ISF schedule found."), destination: .isf, verdict: .needsData)]
        }
        let all = corrections(ctx)
        var reviews: [Review] = []
        var summary: [String] = []
        for (index, segment) in schedule.enumerated() {
            let label = ctx.segmentLabel(schedule, index: index)
            let episodes = all.filter { ctx.segmentIndex(schedule, minute: ctx.minuteOfDay($0.date)) == index }
            guard episodes.count >= 6, ctx.distinctDays(episodes.map(\.date)) >= 4, let miss = median(episodes.map(\.miss)) else { continue }
            let lows = episodes.filter(\.low).count
            let current = "\(glucoseText(segment.value, ctx))/U"
            let basis = String(localized: "\(episodes.count) fasting corrections from over 180 \(label): 3 h later glucose was a median \(glucoseText(abs(miss), ctx)) \(miss >= 0 ? "above" : "below") the loop's prediction; \(lows) ended low.")
            let adjust = { (fraction: Double) -> DuoInsightEngine.Suggestion? in
                // ISF uses whole mg/dL steps
                let raw = segment.value * (1 + fraction)
                let rounded = fraction > 0 ? raw.rounded(.down) : raw.rounded(.up)
                guard rounded != segment.value, rounded > 0 else { return nil }
                return DuoInsightEngine.Suggestion(setting: .basal, segmentStartMinute: segment.startMinute, currentValue: segment.value, suggestedValue: rounded)
            }
            if (lows >= 3 && Double(lows) >= Double(episodes.count) * 0.25) || miss < -40, let s = adjust(0.10) {
                reviews.append(review(ctx, id: "isf-\(segment.startMinute)", group: .schedules, name: String(localized: "ISF \(label)"),
                                      current: current, suggested: "\(glucoseText(s.suggestedValue, ctx))/U (+10%, weaker)",
                                      moreInsulin: false, evidence: basis, destination: .isf))
            } else if miss > 40, lows == 0, let s = adjust(-0.10) {
                reviews.append(review(ctx, id: "isf-\(segment.startMinute)", group: .schedules, name: String(localized: "ISF \(label)"),
                                      current: current, suggested: "\(glucoseText(s.suggestedValue, ctx))/U (−10%, stronger)",
                                      moreInsulin: true, evidence: basis, destination: .isf))
            } else {
                summary.append("\(label): \(miss >= 0 ? "+" : "")\(Int(miss.rounded())) mg/dL vs prediction")
            }
        }
        if reviews.isEmpty {
            reviews.append(keep(
                id: "isf", group: .schedules, name: String(localized: "Insulin sensitivity (ISF)"),
                current: schedule.map { glucoseText($0.value, ctx) }.joined(separator: ", "),
                evidence: summary.isEmpty
                    ? String(localized: "Need 6 fasting corrections from over 180 on 4+ days per ISF segment.")
                    : String(localized: "Corrections land close to prediction: \(summary.joined(separator: "; "))."),
                destination: .isf, verdict: summary.isEmpty ? .needsData : .keep
            ))
        }
        return reviews
    }

    // MARK: - Targets (goal: 100)

    private static func targetReviews(_ ctx: Context) -> [Review] {
        let schedule = ctx.s.target.sorted { $0.startMinute < $1.startMinute }
        guard !schedule.isEmpty else { return [] }
        var reviews: [Review] = []
        for (index, segment) in schedule.enumerated() {
            let label = ctx.segmentLabel(schedule, index: index)
            let inSegment = ctx.readings.filter { ctx.segmentIndex(schedule, minute: ctx.minuteOfDay($0.date)) == index }
            guard inSegment.count >= 288 else { continue }
            let lowPct = Double(inSegment.filter { $0.value < 70 }.count) / Double(inSegment.count) * 100
            let mean = Double(inSegment.reduce(0) { $0 + $1.value }) / Double(inSegment.count)
            let current = glucoseText(segment.value, ctx)
            let basis = String(localized: "\(label): average \(glucoseText(mean, ctx)), \(fmt(lowPct, 1 ... 1))% low.")
            if lowPct > 4 {
                let suggested = max(100, (segment.value + 10).rounded())
                if suggested > segment.value {
                    reviews.append(review(ctx, id: "target-\(segment.startMinute)", group: .schedules, name: String(localized: "Target \(label)"),
                                          current: current, suggested: glucoseText(suggested, ctx), moreInsulin: false,
                                          evidence: basis + " " + String(localized: "Lows are above 4% here; a higher target makes the loop less aggressive."),
                                          destination: .targets))
                }
            } else if segment.value > 100, lowPct < 2, mean > 110 {
                let suggested = max(100, (segment.value - 10).rounded())
                reviews.append(review(ctx, id: "target-\(segment.startMinute)", group: .schedules, name: String(localized: "Target \(label)"),
                                      current: current, suggested: glucoseText(suggested, ctx), moreInsulin: true,
                                      evidence: basis + " " + String(localized: "Lows are under 2%, so there is room to move toward your 100 goal in 10-point steps."),
                                      destination: .targets))
            }
        }
        if reviews.isEmpty {
            reviews.append(keep(id: "target", group: .schedules, name: String(localized: "Glucose targets"),
                                current: schedule.map { glucoseText($0.value, ctx) }.joined(separator: ", "),
                                evidence: String(localized: "Targets are at or near 100 with lows in check, or there isn't a full day of data per segment yet."),
                                destination: .targets))
        }
        return reviews
    }

    // MARK: - Max IOB

    private static func maxIOBReview(_ ctx: Context) -> Review {
        let name = String(localized: "Max IOB")
        let maxIOB = ctx.s.maxIOB
        let current = "\(fmt(maxIOB, 0 ... 1)) U"
        let limited = ctx.dets.filter { $0.maxIOBLimited && ($0.glucose ?? 0) > 180 }
        let episodes = ctx.episodes(limited.map(\.date), spacing: 3600)
        let lowsAfter = episodes.filter { ctx.hasLow(from: $0, to: $0.addingTimeInterval(4 * 3600)) }.count
        let nearCap = ctx.dets.filter { maxIOB > 0 && ($0.iob ?? 0) >= maxIOB * 0.9 }
        let lowsAfterNearCap = ctx.episodes(nearCap.map(\.date), spacing: 3600)
            .filter { ctx.hasLow(from: $0, to: $0.addingTimeInterval(3 * 3600)) }.count
        let step = max(0.5, ((maxIOB * 0.1) * 2).rounded() / 2)

        if maxIOB <= 0 {
            let highestBasal = ctx.s.basal.map(\.value).max() ?? 0
            let start = max(0.5, ((highestBasal * 3) * 2).rounded() / 2)
            return review(ctx, id: "maxIOB", group: .limits, name: name, current: current,
                          suggested: "\(fmt(start, 0 ... 1)) U", moreInsulin: true,
                          evidence: String(localized: "Max IOB is 0, so the loop can only lower basal, never add insulin. 3× your highest basal rate is the usual OpenAPS starting point."),
                          destination: .unitsAndLimits)
        }
        if lowsAfterNearCap >= 3 {
            return review(ctx, id: "maxIOB", group: .limits, name: name, current: current,
                          suggested: "\(fmt(max(0.5, maxIOB - step), 0 ... 1)) U", moreInsulin: false,
                          evidence: String(localized: "\(lowsAfterNearCap) lows followed IOB at 90%+ of Max IOB."),
                          destination: .unitsAndLimits)
        }
        if episodes.count >= 5, ctx.distinctDays(episodes) >= 3, lowsAfter == 0 {
            return review(ctx, id: "maxIOB", group: .limits, name: name, current: current,
                          suggested: "\(fmt(maxIOB + step, 0 ... 1)) U", moreInsulin: true,
                          evidence: String(localized: "Max IOB stopped the loop from correcting \(episodes.count) times while over 180 (\(ctx.distinctDays(episodes)) days), with no lows in the 4 h after."),
                          destination: .unitsAndLimits)
        }
        return keep(id: "maxIOB", group: .limits, name: name, current: current,
                    evidence: String(localized: "Max IOB limited the loop \(episodes.count) times while over 180; \(lowsAfter) of those were followed by a low."),
                    destination: .unitsAndLimits)
    }

    // MARK: - SMB minutes

    private static func smbMinuteReviews(_ ctx: Context) -> [Review] {
        func one(id: String, name: String, value: Double, withCOB: Bool) -> Review {
            let current = String(localized: "\(Int(value)) min")
            let capped = ctx.dets.filter { $0.smbCapped && (withCOB ? $0.cob > 0 : $0.cob <= 0) && ($0.glucose ?? 0) > 150 }
            let episodes = ctx.episodes(capped.map(\.date), spacing: 3600)
            let lowsAfter = episodes.filter { ctx.hasLow(from: $0, to: $0.addingTimeInterval(3 * 3600)) }.count
            if lowsAfter >= 3, value > 15 {
                return review(ctx, id: id, group: .limits, name: name, current: current,
                              suggested: String(localized: "\(Int(value - 15)) min"), moreInsulin: false,
                              evidence: String(localized: "\(lowsAfter) lows within 3 h after a full-size SMB."),
                              destination: .smb)
            }
            if episodes.count >= 8, ctx.distinctDays(episodes) >= 3, lowsAfter == 0, value < 120 {
                return review(ctx, id: id, group: .limits, name: name, current: current,
                              suggested: String(localized: "\(Int(min(120, value + 15))) min"), moreInsulin: true,
                              evidence: String(localized: "SMBs hit this cap \(episodes.count) times above 150 (\(ctx.distinctDays(episodes)) days) with no lows after."),
                              destination: .smb)
            }
            return keep(id: id, group: .limits, name: name, current: current,
                        evidence: String(localized: "SMBs hit this cap \(episodes.count) times above 150; \(lowsAfter) were followed by a low."),
                        destination: .smb)
        }
        return [
            one(id: "maxSMB", name: String(localized: "Max SMB basal minutes"), value: ctx.s.maxSMBMinutes, withCOB: true),
            one(id: "maxUAM", name: String(localized: "Max UAM SMB basal minutes"), value: ctx.s.maxUAMMinutes, withCOB: false)
        ]
    }

    private static func smbRatioReview(_ ctx: Context) -> Review {
        let name = String(localized: "SMB delivery ratio")
        let value = ctx.s.smbDeliveryRatio
        let current = fmt(value, 1 ... 2)
        let big = ctx.smbs.filter { $0.amount >= 0.5 }
        let lowsAfter = ctx.episodes(big.map(\.date), spacing: 2 * 3600)
            .filter { ctx.hasLow(from: $0, to: $0.addingTimeInterval(2 * 3600)) }.count
        let capped = ctx.dets.filter(\.smbCapped).count
        if lowsAfter >= 4, value > 0.3 {
            return review(ctx, id: "smbRatio", group: .limits, name: name, current: current,
                          suggested: fmt(value - 0.1, 1 ... 2), moreInsulin: false,
                          evidence: String(localized: "\(lowsAfter) lows within 2 h after SMBs of 0.5 U or more."),
                          destination: .algorithmAdvanced)
        }
        if lowsAfter == 0, capped < 12, ctx.abovePct > 25, value < 0.7 {
            return review(ctx, id: "smbRatio", group: .limits, name: name, current: current,
                          suggested: fmt(value + 0.1, 1 ... 2), moreInsulin: true,
                          evidence: String(localized: "\(Int(ctx.abovePct.rounded()))% of time over 180, SMBs rarely hit their size cap and none were followed by lows. A higher ratio gives more of each SMB up front."),
                          destination: .algorithmAdvanced)
        }
        return keep(id: "smbRatio", group: .limits, name: name, current: current,
                    evidence: String(localized: "\(lowsAfter) lows after larger SMBs; \(Int(ctx.abovePct.rounded()))% of time over 180."),
                    destination: .algorithmAdvanced)
    }

    // MARK: - Autosens

    private static func autosensReviews(_ ctx: Context) -> [Review] {
        let ratios = ctx.dets.compactMap(\.sensitivityRatio)
        guard ratios.count >= 288 else {
            return [keep(id: "autosens", group: .limits, name: String(localized: "Autosens max / min"),
                         current: "\(fmt(ctx.s.autosensMax, 1 ... 2)) / \(fmt(ctx.s.autosensMin, 1 ... 2))",
                         evidence: String(localized: "Not enough loop history to judge autosens yet."), destination: .autosens, verdict: .needsData)]
        }
        let atMax = Double(ratios.filter { $0 >= ctx.s.autosensMax - 0.005 }.count) / Double(ratios.count)
        let atMin = Double(ratios.filter { $0 <= ctx.s.autosensMin + 0.005 }.count) / Double(ratios.count)
        let range = "\(fmt(ratios.min() ?? 1, 2 ... 2))–\(fmt(ratios.max() ?? 1, 2 ... 2))"
        var reviews: [Review] = []

        if atMax >= 0.2, ctx.abovePct > 25, ctx.s.autosensMax < 2 {
            reviews.append(review(ctx, id: "autosensMax", group: .limits, name: String(localized: "Autosens max"),
                                  current: fmt(ctx.s.autosensMax, 1 ... 2), suggested: fmt(min(2, ctx.s.autosensMax + 0.1), 1 ... 2), moreInsulin: true,
                                  evidence: String(localized: "Autosens sat at its max \(pct(atMax)) of the time while \(Int(ctx.abovePct.rounded()))% of time was over 180."),
                                  destination: .autosens))
        } else {
            reviews.append(keep(id: "autosensMax", group: .limits, name: String(localized: "Autosens max"), current: fmt(ctx.s.autosensMax, 1 ... 2),
                                evidence: String(localized: "Ratio ranged \(range); at the max \(pct(atMax)) of the time."), destination: .autosens))
        }
        if atMin >= 0.2, ctx.belowPct > 4, ctx.s.autosensMin > 0.5 {
            reviews.append(review(ctx, id: "autosensMin", group: .limits, name: String(localized: "Autosens min"),
                                  current: fmt(ctx.s.autosensMin, 1 ... 2), suggested: fmt(max(0.5, ctx.s.autosensMin - 0.05), 1 ... 2), moreInsulin: false,
                                  evidence: String(localized: "Autosens sat at its min \(pct(atMin)) of the time while lows were \(fmt(ctx.belowPct, 1 ... 1))%."),
                                  destination: .autosens))
        } else {
            reviews.append(keep(id: "autosensMin", group: .limits, name: String(localized: "Autosens min"), current: fmt(ctx.s.autosensMin, 1 ... 2),
                                evidence: String(localized: "At the min \(pct(atMin)) of the time; lows \(fmt(ctx.belowPct, 1 ... 1))%."), destination: .autosens))
        }
        return reviews
    }

    // MARK: - Dynamic ISF

    private static func dynamicISFReview(_ ctx: Context) -> Review {
        let name = ctx.s.sigmoid ? String(localized: "Dynamic ISF sigmoid factor") : String(localized: "Dynamic ISF adjustment factor")
        guard ctx.s.dynamicISF else {
            return keep(id: "dynISF", group: .limits, name: String(localized: "Dynamic ISF"), current: String(localized: "Off"),
                        evidence: String(localized: "Not in use; review the profile ISF above instead."), destination: .dynamicISF, verdict: .notInUse)
        }
        let value = ctx.s.sigmoid ? ctx.s.adjustmentFactorSigmoid : ctx.s.adjustmentFactor
        let all = corrections(ctx)
        guard all.count >= 8, let miss = median(all.map(\.miss)) else {
            return keep(id: "dynISF", group: .limits, name: name, current: fmt(value, 1 ... 2),
                        evidence: String(localized: "Need 8 fasting corrections from over 180 to judge it."), destination: .dynamicISF, verdict: .needsData)
        }
        let lows = all.filter(\.low).count
        let basis = String(localized: "\(all.count) corrections: median \(Int(abs(miss).rounded())) mg/dL \(miss >= 0 ? "above" : "below") prediction after 3 h, \(lows) ended low.")
        if (lows >= 3 && Double(lows) >= Double(all.count) * 0.25) || miss < -40, value > 0.2 {
            return review(ctx, id: "dynISF", group: .limits, name: name, current: fmt(value, 1 ... 2), suggested: fmt(value - 0.1, 1 ... 2),
                          moreInsulin: false, evidence: basis, destination: .dynamicISF)
        }
        if miss > 40, lows == 0, value < 1.5 {
            return review(ctx, id: "dynISF", group: .limits, name: name, current: fmt(value, 1 ... 2), suggested: fmt(value + 0.1, 1 ... 2),
                          moreInsulin: true, evidence: basis, destination: .dynamicISF)
        }
        return keep(id: "dynISF", group: .limits, name: name, current: fmt(value, 1 ... 2), evidence: basis, destination: .dynamicISF)
    }

    // MARK: - Feature toggles

    private static func uamReview(_ ctx: Context) -> Review {
        let name = String(localized: "Enable UAM")
        // rises of 50+ in an hour with no carbs logged in the 2 h before
        var rises: [Date] = []
        var index = 0
        while index < ctx.readings.count {
            let reading = ctx.readings[index]
            if let later = ctx.window(from: reading.date.addingTimeInterval(55 * 60), to: reading.date.addingTimeInterval(65 * 60)).first,
               later.value - reading.value >= 50,
               !ctx.carbs.contains(where: { $0.date <= later.date && later.date.timeIntervalSince($0.date) < 2 * 3600 })
            {
                rises.append(reading.date)
                index += 24 // skip ahead 2 h
                continue
            }
            index += 1
        }
        let current = ctx.s.enableUAM ? String(localized: "On") : String(localized: "Off")
        if !ctx.s.enableUAM, rises.count >= 5 {
            return review(ctx, id: "uam", group: .features, name: name, current: current, suggested: String(localized: "On"), moreInsulin: true,
                          evidence: String(localized: "\(rises.count) rises of 50+ mg/dL in an hour with no carbs logged. UAM lets the loop respond to these."),
                          destination: .smb)
        }
        return keep(id: "uam", group: .features, name: name, current: current,
                    evidence: String(localized: "\(rises.count) unannounced rises of 50+ mg/dL in an hour."), destination: .smb)
    }

    private static func smbWithCOBReview(_ ctx: Context) -> Review {
        let name = String(localized: "Enable SMB with COB")
        let outcomes = mealOutcomes(ctx)
        let highs = outcomes.filter(\.high).count
        let lows = outcomes.filter(\.low).count
        let on = ctx.s.enableSMBWithCOB || ctx.s.enableSMBAlways
        let current = ctx.s.enableSMBAlways ? String(localized: "On (SMB always)") : (ctx.s.enableSMBWithCOB ? String(localized: "On") : String(localized: "Off"))
        if !on, outcomes.count >= 5, Double(highs) >= Double(outcomes.count) * 0.5, lows == 0 {
            return review(ctx, id: "smbCOB", group: .features, name: name, current: current, suggested: String(localized: "On"), moreInsulin: true,
                          evidence: String(localized: "\(highs) of \(outcomes.count) meals went high with no post-meal lows."),
                          destination: .smb)
        }
        return keep(id: "smbCOB", group: .features, name: name, current: current,
                    evidence: String(localized: "\(highs) of \(outcomes.count) meals went high, \(lows) went low."), destination: .smb)
    }

    private static func smbHighBGReview(_ ctx: Context) -> Review {
        let name = String(localized: "Enable SMB with high BG")
        let current = ctx.s.enableSMBHighBG
            ? String(localized: "On above \(glucoseText(ctx.s.smbHighBGTarget, ctx))")
            : String(localized: "Off")
        if !ctx.s.enableSMBHighBG, !ctx.s.enableSMBAlways, ctx.abovePct > 25 {
            return review(ctx, id: "smbHigh", group: .features, name: name, current: current,
                          suggested: String(localized: "On above \(glucoseText(160, ctx))"), moreInsulin: true,
                          evidence: String(localized: "\(Int(ctx.abovePct.rounded()))% of time over 180 (goal under 25%)."),
                          destination: .smb)
        }
        return keep(id: "smbHigh", group: .features, name: name, current: current,
                    evidence: String(localized: "\(Int(ctx.abovePct.rounded()))% of time over 180."), destination: .smb)
    }

    private static func exerciseReview(_ ctx: Context) -> Review {
        let name = String(localized: "High temp target raises sensitivity")
        let current = ctx.s.highTempTargetRaisesSensitivity ? String(localized: "On") : String(localized: "Off")
        let workouts = ctx.input.health.workouts.filter { $0.start >= (ctx.readings.first?.date ?? .distantPast) }
        guard !workouts.isEmpty else {
            return keep(id: "exercise", group: .features, name: name, current: current,
                        evidence: String(localized: "No workouts found in Apple Health for the last two weeks."), destination: .targetBehavior, verdict: .needsData)
        }
        let withLows = workouts.filter { ctx.hasLow(from: $0.start, to: $0.end.addingTimeInterval(6 * 3600)) }.count
        if withLows >= 2, Double(withLows) >= Double(workouts.count) * 0.25 {
            if !ctx.s.highTempTargetRaisesSensitivity {
                return review(ctx, id: "exercise", group: .features, name: name, current: current, suggested: String(localized: "On"), moreInsulin: false,
                              evidence: String(localized: "\(withLows) of \(workouts.count) workouts had a low during or within 6 h after. Turn this on and start a temp target of \(glucoseText(150, ctx)) about an hour before exercise."),
                              destination: .targetBehavior)
            }
            return review(ctx, id: "exercise", group: .features, name: String(localized: "Exercise temp target"), current: current,
                          suggested: String(localized: "\(glucoseText(150, ctx)) from 1 h before"), moreInsulin: false,
                          evidence: String(localized: "\(withLows) of \(workouts.count) workouts had a low during or within 6 h after."),
                          destination: .targetBehavior)
        }
        return keep(id: "exercise", group: .features, name: name, current: current,
                    evidence: String(localized: "\(workouts.count) workouts, \(withLows) followed by a low."), destination: .targetBehavior)
    }

    private static func thresholdReview(_ ctx: Context) -> Review {
        let name = String(localized: "Minimum safety threshold")
        let current = glucoseText(ctx.s.threshold, ctx)
        if ctx.veryLowPct > 1, ctx.s.threshold < 75 {
            return review(ctx, id: "threshold", group: .features, name: name, current: current,
                          suggested: glucoseText(ctx.s.threshold + 5, ctx), moreInsulin: false,
                          evidence: String(localized: "\(fmt(ctx.veryLowPct, 1 ... 1))% of time under 54 (goal under 1%). A higher threshold makes the loop suspend sooner."),
                          destination: .unitsAndLimits)
        }
        return keep(id: "threshold", group: .features, name: name, current: current,
                    evidence: String(localized: "\(fmt(ctx.veryLowPct, 1 ... 1))% of time under 54."), destination: .unitsAndLimits)
    }

    private static func maxCOBReview(_ ctx: Context) -> Review {
        let name = String(localized: "Max COB")
        let current = "\(Int(ctx.s.maxCOB)) g"
        let biggest = ctx.carbs.map(\.grams).max() ?? 0
        if biggest > ctx.s.maxCOB {
            let suggested = (biggest / 10).rounded(.up) * 10
            return review(ctx, id: "maxCOB", group: .features, name: name, current: current, suggested: "\(Int(suggested)) g", moreInsulin: true,
                          evidence: String(localized: "Your largest carb entry was \(Int(biggest)) g, above Max COB, so part of it was ignored."),
                          destination: .unitsAndLimits)
        }
        return keep(id: "maxCOB", group: .features, name: name, current: current,
                    evidence: String(localized: "Largest carb entry \(Int(biggest)) g fits under Max COB."), destination: .unitsAndLimits)
    }

    /// Settings with no CGM signal strong enough to justify a number.
    private static func unchangedReviews(_ ctx: Context) -> [Review] {
        let reason = String(localized: "CGM and loop data don't give a reliable signal for this one; leave it as is.")
        return [
            keep(id: "peak", group: .unchanged, name: String(localized: "Insulin peak time"),
                 current: ctx.s.useCustomPeakTime ? String(localized: "\(Int(ctx.s.insulinPeakTime)) min (custom)") : String(localized: "Curve default"),
                 evidence: reason, destination: .algorithmAdvanced),
            keep(id: "absorption", group: .unchanged, name: String(localized: "Max meal absorption time"),
                 current: String(localized: "\(fmt(ctx.s.maxMealAbsorptionTime, 0 ... 1)) h"), evidence: reason, destination: .meal),
            keep(id: "carbImpact", group: .unchanged, name: String(localized: "Min 5m carb impact"),
                 current: fmt(ctx.s.min5mCarbImpact, 0 ... 1), evidence: reason, destination: .algorithmAdvanced),
            keep(id: "smbInterval", group: .unchanged, name: String(localized: "SMB interval"),
                 current: String(localized: "\(Int(ctx.s.smbInterval)) min"), evidence: reason, destination: .smb),
            keep(id: "safety", group: .unchanged, name: String(localized: "Basal safety multipliers"),
                 current: "\(fmt(ctx.s.maxDailySafetyMultiplier, 0 ... 1))× / \(fmt(ctx.s.currentBasalSafetyMultiplier, 0 ... 1))×",
                 evidence: String(localized: "Safety caps; changing them isn't recommended from glucose data."), destination: .algorithmAdvanced),
            keep(id: "halfBasal", group: .unchanged, name: String(localized: "Half basal exercise target"),
                 current: glucoseText(ctx.s.halfBasalExerciseTarget, ctx), evidence: reason, destination: .targetBehavior)
        ]
    }

    // MARK: - Life factors

    private static func lifeFactors(_ ctx: Context) -> [LifeFactor] {
        let health = ctx.input.health
        let calendar = ctx.calendar
        var factors: [LifeFactor] = []

        func dayStats(_ day: Date, fromHour: Int = 0, toHour: Int = 24) -> (mean: Double, tir: Double)? {
            let start = day.addingTimeInterval(Double(fromHour) * 3600)
            let end = day.addingTimeInterval(Double(toHour) * 3600)
            let values = ctx.window(from: start, to: end).map(\.value)
            guard values.count >= (toHour - fromHour) * 8 else { return nil }
            let mean = Double(values.reduce(0, +)) / Double(values.count)
            let tir = Double(values.filter { $0 >= 70 && $0 <= 140 }.count) / Double(values.count) * 100
            return (mean, tir)
        }

        func compare(_ a: [(mean: Double, tir: Double)], _ b: [(mean: Double, tir: Double)]) -> (Double, Double)? {
            guard a.count >= 3, b.count >= 3 else { return nil }
            let meanA = a.map(\.mean).reduce(0, +) / Double(a.count)
            let meanB = b.map(\.mean).reduce(0, +) / Double(b.count)
            let tirA = a.map(\.tir).reduce(0, +) / Double(a.count)
            let tirB = b.map(\.tir).reduce(0, +) / Double(b.count)
            return (meanA - meanB, tirA - tirB)
        }

        func effect(_ diff: (Double, Double)) -> String {
            String(localized: "average \(diff.0 >= 0 ? "+" : "−")\(glucoseText(abs(diff.0), ctx)), time 70–140 \(diff.1 >= 0 ? "+" : "−")\(Int(abs(diff.1).rounded())) points")
        }

        // exercise
        let workouts = health.workouts.filter { $0.start >= (ctx.readings.first?.date ?? .distantPast) }
        if !workouts.isEmpty {
            var drops: [Double] = []
            var lows = 0
            for workout in workouts {
                guard let startBG = ctx.glucose(near: workout.start) else { continue }
                let after = ctx.window(from: workout.start, to: workout.end.addingTimeInterval(6 * 3600)).map(\.value)
                if let lowest = after.min() { drops.append(startBG - Double(lowest)) }
                if after.filter({ $0 < 70 }).count >= 3 { lows += 1 }
            }
            let names = Dictionary(grouping: workouts, by: \.name).sorted { $0.value.count > $1.value.count }.prefix(2).map(\.key)
            if let drop = median(drops) {
                factors.append(LifeFactor(
                    title: String(localized: "Exercise"),
                    icon: "figure.run",
                    finding: String(localized: "\(workouts.count) workouts (\(names.joined(separator: ", "))). Glucose fell a median \(glucoseText(max(0, drop), ctx)) during and in the 6 h after; \(lows) ended in a low.")
                ))
            }
        }

        // sleep
        let shortNights = health.nights.filter { $0.hoursAsleep < 6 }.compactMap { dayStats($0.day, fromHour: 6, toHour: 22) }
        let goodNights = health.nights.filter { $0.hoursAsleep >= 7 }.compactMap { dayStats($0.day, fromHour: 6, toHour: 22) }
        if let diff = compare(shortNights, goodNights) {
            factors.append(LifeFactor(
                title: String(localized: "Sleep"),
                icon: "bed.double.fill",
                finding: String(localized: "Days after under 6 h of sleep vs 7 h or more: \(effect(diff)).")
            ))
        } else if !health.nights.isEmpty {
            let avg = health.nights.map(\.hoursAsleep).reduce(0, +) / Double(health.nights.count)
            factors.append(LifeFactor(
                title: String(localized: "Sleep"),
                icon: "bed.double.fill",
                finding: String(localized: "Averaging \(fmt(avg, 1 ... 1)) h asleep over \(health.nights.count) nights; need 3 short and 3 full nights to compare.")
            ))
        }

        // dawn rise (no Health needed)
        let dawn = Set(ctx.readings.map { calendar.startOfDay(for: $0.date) }).compactMap { day -> Double? in
            guard let at3 = ctx.glucose(near: day.addingTimeInterval(3 * 3600)),
                  let at7 = ctx.glucose(near: day.addingTimeInterval(7 * 3600)),
                  !ctx.carbs.contains(where: { $0.date >= day.addingTimeInterval(-4 * 3600) && $0.date <= day.addingTimeInterval(7 * 3600) })
            else { return nil }
            return at7 - at3
        }
        if dawn.count >= 5, let rise = median(dawn), abs(rise) >= 20 {
            factors.append(LifeFactor(
                title: String(localized: "Early morning"),
                icon: "sunrise.fill",
                finding: String(localized: "From 3 to 7 am glucose \(rise > 0 ? "rose" : "fell") a median \(glucoseText(abs(rise), ctx)) on \(dawn.count) fasting nights.")
            ))
        }

        // stress (HRV low days, resting heart rate high days)
        func split(_ values: [Date: Double], lowIsStress: Bool) -> (Double, Double)? {
            guard values.count >= 8 else { return nil }
            let sorted = values.values.sorted()
            let q1 = sorted[sorted.count / 4]
            let q3 = sorted[(sorted.count * 3) / 4]
            let stressed = values.filter { lowIsStress ? $0.value <= q1 : $0.value >= q3 }.compactMap { dayStats($0.key) }
            let calm = values.filter { lowIsStress ? $0.value > q1 : $0.value < q3 }.compactMap { dayStats($0.key) }
            return compare(stressed, calm)
        }
        if let diff = split(health.hrv, lowIsStress: true) {
            factors.append(LifeFactor(
                title: String(localized: "Stress (HRV)"),
                icon: "waveform.path.ecg",
                finding: String(localized: "Your lowest-HRV days, a common sign of stress or poor recovery, vs other days: \(effect(diff)).")
            ))
        }
        if let diff = split(health.restingHeartRate, lowIsStress: false) {
            factors.append(LifeFactor(
                title: String(localized: "Resting heart rate"),
                icon: "heart.fill",
                finding: String(localized: "Days with your highest resting heart rate (stress, illness, poor sleep) vs other days: \(effect(diff)).")
            ))
        }

        // activity
        if health.steps.count >= 8 {
            let sorted = health.steps.values.sorted()
            let q1 = sorted[sorted.count / 4]
            let q3 = sorted[(sorted.count * 3) / 4]
            let active = health.steps.filter { $0.value >= q3 }.compactMap { dayStats($0.key) }
            let quiet = health.steps.filter { $0.value <= q1 }.compactMap { dayStats($0.key) }
            if let diff = compare(active, quiet) {
                factors.append(LifeFactor(
                    title: String(localized: "Activity"),
                    icon: "figure.walk",
                    finding: String(localized: "Your most active days (\(Int(q3)) + steps) vs least active (under \(Int(q1))): \(effect(diff)).")
                ))
            }
        }
        return factors
    }
}
