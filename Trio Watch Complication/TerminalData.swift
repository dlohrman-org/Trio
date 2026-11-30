import Foundation
import HealthKit
import os

/// Which Home Assistant entities the terminal complications read.
/// Change an entity ID here if you rename or replace a sensor in HA.
enum TerminalEntities {
    static let solarPower = "sensor.inverter_pv_power" // W, now
    static let solarToday = "sensor.inverter_today_production" // kWh, today
    static let lock = "lock.front_door"
    static let weather = "weather.pirateweather"
    /// Gauge full-scale for the solar ring, in kW.
    static let solarPeakKW = 6.0
}

struct HomeSnapshot: Codable, Equatable {
    var fetched: Date
    var solarW: Double?
    var solarKWh: Double?
    var lock: String?
    var condition: String?
    var temperature: Double?

    static let sample = HomeSnapshot(
        fetched: Date(),
        solarW: 3420,
        solarKWh: 14.6,
        lock: "locked",
        condition: "partlycloudy",
        temperature: 78
    )
}

enum HomeStore {
    private static let key = "terminal.home.snapshot"
    private static let logger = Logger(subsystem: "Trio", category: "TerminalHome")

    private static var defaults: UserDefaults { ComplicationStore.defaults ?? .standard }

    static var isConfigured: Bool { !HASecrets.baseURL.isEmpty && !HASecrets.token.isEmpty }

    static func cached() -> HomeSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(HomeSnapshot.self, from: data)
    }

    /// One request to HA's template API returns every value the face needs.
    static func refresh() async -> HomeSnapshot? {
        guard isConfigured,
              let url = URL(string: HASecrets.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/template")
        else { return cached() }

        let template = """
        {"pv":"{{ states('\(TerminalEntities.solarPower)') }}",\
        "kwh":"{{ states('\(TerminalEntities.solarToday)') }}",\
        "lock":"{{ states('\(TerminalEntities.lock)') }}",\
        "wx":"{{ states('\(TerminalEntities.weather)') }}",\
        "t":"{{ state_attr('\(TerminalEntities.weather)','temperature') }}"}
        """

        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("Bearer \(HASecrets.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["template": template])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let values = try JSONSerialization.jsonObject(with: data) as? [String: String]
            else { return cached() }

            let snapshot = HomeSnapshot(
                fetched: Date(),
                solarW: Double(values["pv"] ?? ""),
                solarKWh: Double(values["kwh"] ?? ""),
                lock: values["lock"],
                condition: values["wx"],
                temperature: Double(values["t"] ?? "")
            )
            if let encoded = try? JSONEncoder().encode(snapshot) {
                defaults.set(encoded, forKey: key)
            }
            return snapshot
        } catch {
            logger.error("HA fetch failed: \(error.localizedDescription, privacy: .public)")
            return cached()
        }
    }
}

enum HeartStore {
    private static let store = HKHealthStore()

    /// Most recent heart-rate sample from the last three hours.
    static func latest() async -> (bpm: Double, date: Date)? {
        guard HKHealthStore.isHealthDataAvailable() else { return nil }
        let type = HKQuantityType(.heartRate)
        let predicate = HKQuery.predicateForSamples(withStart: Date().addingTimeInterval(-3 * 3600), end: nil)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 1
        )
        guard let sample = try? await descriptor.result(for: store).first else { return nil }
        return (sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())), sample.endDate)
    }
}
