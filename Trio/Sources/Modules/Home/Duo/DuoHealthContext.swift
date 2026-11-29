import Foundation
import HealthKit

/// Exercise, sleep and stress signals read from Apple Health (read-only).
struct DuoHealthContext: Sendable {
    struct Workout: Sendable {
        let start: Date
        let end: Date
        let name: String
    }

    struct Night: Sendable {
        /// Morning the night ends on (start of day).
        let day: Date
        let hoursAsleep: Double
    }

    var workouts: [Workout] = []
    var nights: [Night] = []
    /// Daily values keyed by start of day.
    var hrv: [Date: Double] = [:]
    var restingHeartRate: [Date: Double] = [:]
    var steps: [Date: Double] = [:]

    var isEmpty: Bool { workouts.isEmpty && nights.isEmpty && hrv.isEmpty && restingHeartRate.isEmpty && steps.isEmpty }
}

/// Reads `DuoHealthContext` with its own store; Trio's existing HealthKit code only writes.
enum DuoHealthContextReader {
    private static let requestedKey = "DuoHealthContextReader.requested"

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Apple never reveals whether read access was granted, only whether we asked.
    static var hasRequested: Bool { UserDefaults.standard.bool(forKey: requestedKey) }

    private static let store = HKHealthStore()

    private static var readTypes: Set<HKObjectType> {
        [
            HKObjectType.workoutType(),
            HKCategoryType(.sleepAnalysis),
            HKQuantityType(.heartRateVariabilitySDNN),
            HKQuantityType(.restingHeartRate),
            HKQuantityType(.stepCount)
        ]
    }

    static func requestAuthorization() async -> Bool {
        guard isAvailable else { return false }
        do {
            try await store.requestAuthorization(toShare: [], read: readTypes)
            UserDefaults.standard.set(true, forKey: requestedKey)
            return true
        } catch {
            warning(.healthKit, "Health read authorization failed", error: error)
            return false
        }
    }

    static func fetch(days: Int) async -> DuoHealthContext {
        guard isAvailable, hasRequested else { return DuoHealthContext() }
        let calendar = Calendar.current
        let end = Date()
        let start = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: end)) ?? end
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end)

        var context = DuoHealthContext()

        // workouts
        do {
            let descriptor = HKSampleQueryDescriptor(
                predicates: [.workout(predicate)],
                sortDescriptors: [SortDescriptor(\.startDate)]
            )
            context.workouts = try await descriptor.result(for: store).map {
                DuoHealthContext.Workout(start: $0.startDate, end: $0.endDate, name: name(for: $0.workoutActivityType))
            }
        } catch {
            debug(.healthKit, "Duo dashboard: no workouts read (\(error.localizedDescription))")
        }

        // sleep: asleep time per night, credited to the morning it ends on
        do {
            let descriptor = HKSampleQueryDescriptor(
                predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: predicate)],
                sortDescriptors: [SortDescriptor(\.startDate)]
            )
            let asleepValues = Set(HKCategoryValueSleepAnalysis.allAsleepValues.map(\.rawValue))
            var hoursByMorning: [Date: Double] = [:]
            for sample in try await descriptor.result(for: store) where asleepValues.contains(sample.value) {
                // anything ending before 6 pm belongs to that morning's night
                let shifted = sample.endDate.addingTimeInterval(6 * 3600)
                let morning = calendar.startOfDay(for: shifted)
                hoursByMorning[morning, default: 0] += sample.endDate.timeIntervalSince(sample.startDate) / 3600
            }
            context.nights = hoursByMorning
                .filter { $0.value >= 2 }
                .map { DuoHealthContext.Night(day: $0.key, hoursAsleep: $0.value) }
                .sorted { $0.day < $1.day }
        } catch {
            debug(.healthKit, "Duo dashboard: no sleep read (\(error.localizedDescription))")
        }

        context.hrv = await daily(.heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), options: .discreteAverage, start: start, end: end)
        context.restingHeartRate = await daily(
            .restingHeartRate,
            unit: HKUnit.count().unitDivided(by: .minute()),
            options: .discreteAverage,
            start: start,
            end: end
        )
        context.steps = await daily(.stepCount, unit: .count(), options: .cumulativeSum, start: start, end: end)
        return context
    }

    private static func daily(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        options: HKStatisticsOptions,
        start: Date,
        end: Date
    ) async -> [Date: Double] {
        let calendar = Calendar.current
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: HKQuantityType(identifier), predicate: HKQuery.predicateForSamples(withStart: start, end: end)),
            options: options,
            anchorDate: calendar.startOfDay(for: start),
            intervalComponents: DateComponents(day: 1)
        )
        do {
            let collection = try await descriptor.result(for: store)
            var values: [Date: Double] = [:]
            collection.enumerateStatistics(from: start, to: end) { statistics, _ in
                let quantity = options.contains(.cumulativeSum) ? statistics.sumQuantity() : statistics.averageQuantity()
                if let value = quantity?.doubleValue(for: unit) {
                    values[calendar.startOfDay(for: statistics.startDate)] = value
                }
            }
            return values
        } catch {
            debug(.healthKit, "Duo dashboard: no \(identifier.rawValue) read (\(error.localizedDescription))")
            return [:]
        }
    }

    private static func name(for type: HKWorkoutActivityType) -> String {
        switch type {
        case .walking: return String(localized: "Walk")
        case .running: return String(localized: "Run")
        case .cycling: return String(localized: "Ride")
        case .swimming: return String(localized: "Swim")
        case .hiking: return String(localized: "Hike")
        case .yoga: return String(localized: "Yoga")
        case .traditionalStrengthTraining,
             .functionalStrengthTraining: return String(localized: "Strength")
        case .highIntensityIntervalTraining: return String(localized: "HIIT")
        case .elliptical: return String(localized: "Elliptical")
        case .rowing: return String(localized: "Rowing")
        case .golf: return String(localized: "Golf")
        case .tennis,
             .pickleball: return String(localized: "Racket sport")
        default: return String(localized: "Workout")
        }
    }
}
