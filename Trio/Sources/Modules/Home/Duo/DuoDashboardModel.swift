import CoreData
import Foundation
import Observation

/// Data behind the unfolded iPhone Duo dashboard pane.
///
/// Reads up to 14 days of glucose and carbs on a background Core Data context,
/// then computes range stats, an hourly profile and insights off the main thread.
@MainActor @Observable final class DuoDashboardModel {
    enum Range: String, CaseIterable, Identifiable, Sendable {
        case day
        case week
        case twoWeeks

        var id: String { rawValue }

        var days: Int {
            switch self {
            case .day: return 1
            case .week: return 7
            case .twoWeeks: return 14
            }
        }

        var shortName: String {
            switch self {
            case .day: return String(localized: "24h", comment: "Duo dashboard range: last 24 hours")
            case .week: return String(localized: "7d", comment: "Duo dashboard range: last 7 days")
            case .twoWeeks: return String(localized: "14d", comment: "Duo dashboard range: last 14 days")
            }
        }

        var scopeName: String {
            switch self {
            case .day: return String(localized: "over the last 24 hours")
            case .week: return String(localized: "over the last 7 days")
            case .twoWeeks: return String(localized: "over the last 14 days")
            }
        }
    }

    struct Stats: Sendable {
        var readingCount = 0
        var veryLowPct = 0.0
        var lowPct = 0.0
        var inRangePct = 0.0
        /// Time 70–140 mg/dL: the score the dashboard optimizes.
        var tightRangePct = 0.0
        var highPct = 0.0
        var veryHighPct = 0.0
        var mean: Double?
        var sd: Double?
        /// Share of expected 5-minute readings actually present.
        var coveragePct = 0.0

        var hasData: Bool { mean != nil }
        var belowPct: Double { veryLowPct + lowPct }
        var abovePct: Double { highPct + veryHighPct }
        var cvPct: Double? {
            guard let mean, let sd, mean > 0 else { return nil }
            return sd / mean * 100
        }

        /// Glucose Management Indicator (Bergenstal 2018), from mean mg/dL.
        var gmiPct: Double? { mean.map { 3.31 + 0.02392 * $0 } }
    }

    /// One hour of the day across the selected range (median and quartiles, mg/dL).
    struct HourProfile: Sendable, Identifiable {
        var id: Int { hour }
        let hour: Int
        let p10: Double
        let p25: Double
        let median: Double
        let p75: Double
        let p90: Double
    }

    var range: Range = .week {
        didSet { if oldValue != range { Task { await recompute() } } }
    }

    private(set) var stats = Stats()
    private(set) var profile: [HourProfile] = []
    private(set) var insights = DuoInsightEngine.Output()
    private(set) var advice = DuoSettingsAdvisor.Output()
    private(set) var healthConnected = DuoHealthContextReader.hasRequested
    private(set) var summary: String?
    private(set) var summaryUsesModel = false
    private(set) var isLoading = false
    private(set) var lastRefresh: Date?

    @ObservationIgnored private var readings: [GlucoseReading] = []
    @ObservationIgnored private var carbs: [DuoInsightEngine.CarbEvent] = []
    @ObservationIgnored private var carbRatios: [DuoInsightEngine.ScheduleSegment] = []
    @ObservationIgnored private var basalRates: [DuoInsightEngine.ScheduleSegment] = []
    @ObservationIgnored private var timeInRangeType: TimeInRangeType = .timeInTightRange
    @ObservationIgnored private var determinations: [DuoSettingsAdvisor.Determination] = []
    @ObservationIgnored private var boluses: [DuoSettingsAdvisor.Bolus] = []
    @ObservationIgnored private var settings = DuoSettingsAdvisor.Settings()
    @ObservationIgnored private var health = DuoHealthContext()
    @ObservationIgnored private var units: GlucoseUnits = .mgdL
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    /// Reads at most every 5 minutes unless forced; new readings barely move multi-day stats.
    func refresh(
        fileStorage: FileStorage?,
        basalProfile: [BasalProfileEntry],
        timeInRangeType: TimeInRangeType,
        units: GlucoseUnits,
        force: Bool = false
    ) {
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 5 * 60 { return }
        self.timeInRangeType = timeInRangeType
        self.units = units
        let snapshot = Self.settingsSnapshot(fileStorage: fileStorage, basalProfile: basalProfile)
        settings = snapshot
        carbRatios = snapshot.carbRatio
        basalRates = snapshot.basal

        refreshTask?.cancel()
        refreshTask = Task {
            isLoading = true
            defer { isLoading = false }
            do {
                async let fetchedHealth = DuoHealthContextReader.fetch(days: DuoInsightEngine.windowDays)
                let fetched = try await Self.fetch(days: DuoInsightEngine.windowDays)
                let healthResult = await fetchedHealth
                guard !Task.isCancelled else { return }
                readings = fetched.readings
                carbs = fetched.carbs
                determinations = fetched.determinations
                boluses = fetched.boluses
                health = healthResult
                lastRefresh = Date()
                await recompute()
            } catch {
                warning(.ui, "Duo dashboard fetch failed", error: error)
            }
        }
    }

    /// Asks for read access to workouts, sleep, HRV, resting heart rate and steps, then reloads.
    func connectHealth(fileStorage: FileStorage?, basalProfile: [BasalProfileEntry], timeInRangeType: TimeInRangeType, units: GlucoseUnits) async {
        _ = await DuoHealthContextReader.requestAuthorization()
        healthConnected = DuoHealthContextReader.hasRequested
        refresh(fileStorage: fileStorage, basalProfile: basalProfile, timeInRangeType: timeInRangeType, units: units, force: true)
    }

    private static func settingsSnapshot(fileStorage: FileStorage?, basalProfile: [BasalProfileEntry]) -> DuoSettingsAdvisor.Settings {
        func d(_ value: Decimal) -> Double { NSDecimalNumber(decimal: value).doubleValue }
        var s = DuoSettingsAdvisor.Settings()
        s.basal = basalProfile.map { .init(startMinute: $0.minutes, value: d($0.rate)) }
        if let ratios = fileStorage?.retrieve(OpenAPS.Settings.carbRatios, as: CarbRatios.self) {
            s.carbRatio = ratios.schedule.map { .init(startMinute: $0.offset, value: d($0.ratio)) }
        }
        if let isf = fileStorage?.retrieve(OpenAPS.Settings.insulinSensitivities, as: InsulinSensitivities.self) {
            let factor = isf.units == .mmolL ? 18.0182 : 1
            s.isf = isf.sensitivities.map { .init(startMinute: $0.offset, value: d($0.sensitivity) * factor) }
        }
        if let targets = fileStorage?.retrieve(OpenAPS.Settings.bgTargets, as: BGTargets.self) {
            let factor = targets.units == .mmolL ? 18.0182 : 1
            s.target = targets.targets.map { .init(startMinute: $0.offset, value: d($0.low) * factor) }
        }
        if let p = fileStorage?.retrieve(OpenAPS.Settings.preferences, as: Preferences.self) {
            s.maxIOB = d(p.maxIOB)
            s.maxSMBMinutes = d(p.maxSMBBasalMinutes)
            s.maxUAMMinutes = d(p.maxUAMSMBBasalMinutes)
            s.smbDeliveryRatio = d(p.smbDeliveryRatio)
            s.autosensMax = d(p.autosensMax)
            s.autosensMin = d(p.autosensMin)
            s.dynamicISF = p.useNewFormula
            s.sigmoid = p.sigmoid
            s.adjustmentFactor = d(p.adjustmentFactor)
            s.adjustmentFactorSigmoid = d(p.adjustmentFactorSigmoid)
            s.enableUAM = p.enableUAM
            s.enableSMBWithCOB = p.enableSMBWithCOB
            s.enableSMBAlways = p.enableSMBAlways
            s.enableSMBHighBG = p.enableSMB_high_bg
            s.smbHighBGTarget = d(p.enableSMB_high_bg_target)
            s.highTempTargetRaisesSensitivity = p.highTemptargetRaisesSensitivity
            s.halfBasalExerciseTarget = d(p.halfBasalExerciseTarget)
            s.threshold = d(p.threshold_setting)
            s.maxCOB = d(p.maxCOB)
            s.insulinPeakTime = d(p.insulinPeakTime)
            s.useCustomPeakTime = p.useCustomPeakTime
            s.min5mCarbImpact = d(p.min5mCarbimpact)
            s.maxMealAbsorptionTime = d(p.maxMealAbsorptionTime)
            s.smbInterval = d(p.smbInterval)
            s.currentBasalSafetyMultiplier = d(p.currentBasalSafetyMultiplier)
            s.maxDailySafetyMultiplier = d(p.maxDailySafetyMultiplier)
        }
        return s
    }

    private func recompute() async {
        let range = self.range
        let readings = self.readings
        let carbs = self.carbs
        let carbRatios = self.carbRatios
        let basalRates = self.basalRates
        let tirType = self.timeInRangeType
        let advisorInput = DuoSettingsAdvisor.Input(
            readings: readings,
            carbs: carbs,
            determinations: determinations,
            boluses: boluses,
            settings: settings,
            health: health,
            units: units
        )

        let result = await Task.detached(priority: .utility) {
            let start = Date().addingTimeInterval(-Double(range.days) * 86400)
            let inRange = readings.filter { $0.date >= start }
            let stats = Self.computeStats(inRange, days: range.days, timeInRangeType: tirType)
            let profile = Self.computeProfile(inRange)
            let insights = DuoInsightEngine.analyze(.init(
                readings: readings,
                carbs: carbs,
                carbRatios: carbRatios,
                basalRates: basalRates
            ))
            let advice = DuoSettingsAdvisor.analyze(advisorInput)
            return (stats, profile, insights, advice)
        }.value

        stats = result.0
        profile = result.1
        insights = result.2
        advice = result.3

        guard stats.hasData else {
            summary = nil
            return
        }
        let facts = DuoInsightNarrator.Facts(
            rangeName: range.scopeName,
            timeInRangePct: stats.inRangePct,
            belowPct: stats.belowPct,
            veryLowPct: stats.veryLowPct,
            abovePct: stats.abovePct,
            cvPct: stats.cvPct,
            gmiPct: stats.gmiPct,
            patterns: insights.insights.prefix(3).map { DuoDashboardText.patternSentence($0) }
        )
        let narrated = await DuoInsightNarrator.summary(for: facts)
        guard self.range == range else { return }
        summary = narrated.text
        summaryUsesModel = narrated.usedModel
    }

    // MARK: - Fetch

    private struct Fetched: Sendable {
        let readings: [GlucoseReading]
        let carbs: [DuoInsightEngine.CarbEvent]
        let determinations: [DuoSettingsAdvisor.Determination]
        let boluses: [DuoSettingsAdvisor.Bolus]
    }

    private nonisolated static func fetch(days: Int) async throws -> Fetched {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "DuoDashboardModel.fetch"
        let start = Calendar.current.date(byAdding: .day, value: -(days + 1), to: Date()) ?? Date()

        return try await context.perform {
            let glucoseRequest = NSFetchRequest<NSDictionary>(entityName: "GlucoseStored")
            glucoseRequest.predicate = NSPredicate(format: "date >= %@", start as NSDate)
            glucoseRequest.resultType = .dictionaryResultType
            glucoseRequest.propertiesToFetch = ["glucose", "date"]
            glucoseRequest.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            let readings = try context.fetch(glucoseRequest).compactMap { row -> GlucoseReading? in
                guard let value = (row["glucose"] as? NSNumber)?.intValue, value > 0,
                      let date = row["date"] as? Date else { return nil }
                return GlucoseReading(value: value, date: date)
            }

            let carbRequest = NSFetchRequest<NSDictionary>(entityName: "CarbEntryStored")
            carbRequest.predicate = NSPredicate(format: "date >= %@ AND isFPU != YES AND carbs > 0", start as NSDate)
            carbRequest.resultType = .dictionaryResultType
            carbRequest.propertiesToFetch = ["carbs", "date"]
            let carbs = try context.fetch(carbRequest).compactMap { row -> DuoInsightEngine.CarbEvent? in
                guard let grams = (row["carbs"] as? NSNumber)?.doubleValue,
                      let date = row["date"] as? Date else { return nil }
                return DuoInsightEngine.CarbEvent(date: date, grams: grams)
            }

            func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

            let detRequest = NSFetchRequest<NSDictionary>(entityName: "OrefDetermination")
            detRequest.predicate = NSPredicate(format: "timestamp >= %@ OR deliverAt >= %@", start as NSDate, start as NSDate)
            detRequest.resultType = .dictionaryResultType
            detRequest.propertiesToFetch = [
                "timestamp", "deliverAt", "glucose", "iob", "cob", "insulinReq", "sensitivityRatio",
                "rate", "scheduledBasal", "smbToDeliver", "enacted", "eventualBG", "reason"
            ]
            let determinations = try context.fetch(detRequest).compactMap { row -> DuoSettingsAdvisor.Determination? in
                guard let date = (row["timestamp"] as? Date) ?? (row["deliverAt"] as? Date) else { return nil }
                let reason = row["reason"] as? String ?? ""
                return DuoSettingsAdvisor.Determination(
                    date: date,
                    glucose: number(row["glucose"]),
                    iob: number(row["iob"]),
                    cob: number(row["cob"]) ?? 0,
                    insulinReq: number(row["insulinReq"]),
                    sensitivityRatio: number(row["sensitivityRatio"]),
                    rate: number(row["rate"]),
                    scheduledBasal: number(row["scheduledBasal"]),
                    smb: number(row["smbToDeliver"]) ?? 0,
                    enacted: (row["enacted"] as? NSNumber)?.boolValue ?? false,
                    eventualBG: number(row["eventualBG"]),
                    maxIOBLimited: reason.contains("max_iob"),
                    smbCapped: reason.contains("maxBolus")
                )
            }

            let bolusRequest = NSFetchRequest<NSDictionary>(entityName: "BolusStored")
            bolusRequest.predicate = NSPredicate(format: "pumpEvent.timestamp >= %@", start as NSDate)
            bolusRequest.resultType = .dictionaryResultType
            bolusRequest.propertiesToFetch = ["amount", "isSMB", "pumpEvent.timestamp"]
            let boluses = try context.fetch(bolusRequest).compactMap { row -> DuoSettingsAdvisor.Bolus? in
                guard let date = row["pumpEvent.timestamp"] as? Date, let amount = number(row["amount"]), amount > 0 else { return nil }
                return DuoSettingsAdvisor.Bolus(date: date, amount: amount, isSMB: (row["isSMB"] as? NSNumber)?.boolValue ?? false)
            }

            return Fetched(readings: readings, carbs: carbs, determinations: determinations, boluses: boluses)
        }
    }

    // MARK: - Math

    nonisolated static func computeStats(_ readings: [GlucoseReading], days: Int, timeInRangeType: TimeInRangeType) -> Stats {
        guard !readings.isEmpty else { return Stats() }
        let distribution = GlucoseDailyDistributionStats.compute(
            date: Date(),
            readings: readings,
            highLimit: 180,
            timeInRangeType: timeInRangeType
        )
        let values = readings.map { Double($0.value) }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.count > 1
            ? values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count - 1)
            : 0
        var stats = Stats()
        stats.readingCount = readings.count
        stats.veryLowPct = distribution.veryLowPct
        stats.lowPct = distribution.lowPct
        stats.inRangePct = distribution.inRangePct
        stats.tightRangePct = Double(readings.filter { $0.value >= 70 && $0.value <= 140 }.count) / Double(readings.count) * 100
        stats.highPct = distribution.highPct
        stats.veryHighPct = distribution.veryHighPct
        stats.mean = mean
        stats.sd = variance.squareRoot()
        stats.coveragePct = min(100, Double(readings.count) / Double(days * 288) * 100)
        return stats
    }

    nonisolated static func computeProfile(_ readings: [GlucoseReading]) -> [HourProfile] {
        let calendar = Calendar.current
        let byHour = Dictionary(grouping: readings) { calendar.component(.hour, from: $0.date) }
        return (0 ..< 24).compactMap { hour in
            guard let values = byHour[hour]?.map({ Double($0.value) }).sorted(), values.count >= 6 else { return nil }
            func percentile(_ p: Double) -> Double {
                let position = p * Double(values.count - 1)
                let lower = Int(position)
                let upper = min(lower + 1, values.count - 1)
                return values[lower] + (values[upper] - values[lower]) * (position - Double(lower))
            }
            return HourProfile(
                hour: hour,
                p10: percentile(0.10),
                p25: percentile(0.25),
                median: percentile(0.5),
                p75: percentile(0.75),
                p90: percentile(0.90)
            )
        }
    }
}
