import HealthKit
import SwiftUI
import UserNotifications
import WatchKit
import WidgetKit

@main struct TrioWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @WKApplicationDelegateAdaptor private var delegate: TrioWatchAppDelegate

    init() {
        _ = WatchState.shared
        // restores the watch's own link to the sensor
        _ = WatchCGMHost.shared
        WatchNotificationHandler.shared.configure()
        WatchLogger.shared.info(.lifecycle, "App launched")
    }

    /// Kinds of the terminal complications that read Health or Home Assistant,
    /// which nothing else reloads.
    private nonisolated static let termHomeKinds = [
        "TermHeartComplication",
        "TermSolarComplication",
        "TermLockComplication",
        "TermWeatherComplication"
    ]

    /// The "Term Heart Rate" complication reads heart rate from Health. A complication
    /// can't show the permission prompt, so the app asks once it is on screen, then
    /// redraws the terminal complications so the answer shows at once.
    private nonisolated static func requestHeartRateAccessIfNeeded() {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let store = HKHealthStore()
        let read: Set<HKObjectType> = [HKQuantityType(.heartRate)]
        store.getRequestStatusForAuthorization(toShare: [], read: read) { status, _ in
            guard status == .shouldRequest else { return }
            store.requestAuthorization(toShare: nil, read: read) { granted, error in
                if let error = error {
                    WatchLogger.shared.warning(.lifecycle, "Heart rate permission request failed", error: error)
                }
                WatchLogger.shared.info(.lifecycle, "Heart rate permission answered: \(granted)")
                Self.reloadTermHomeComplications()
            }
        }
    }

    private nonisolated static func reloadTermHomeComplications() {
        termHomeKinds.forEach { WidgetCenter.shared.reloadTimelines(ofKind: $0) }
    }

    var body: some Scene {
        WindowGroup {
            TrioMainWatchView()
        }
        .onChange(of: scenePhase) { _, newScenePhase in
            WatchState.shared.setAppActive(newScenePhase == .active)
            if newScenePhase == .background {
                WatchLogger.shared.info(.lifecycle, "App moved to background")
                WatchLogger.shared.didEnterBackground()
                WatchBackgroundRefresh.schedule()
            } else if newScenePhase == .active {
                Self.requestHeartRateAccessIfNeeded()
                Self.reloadTermHomeComplications()
                // looking at the watch is a wake that is not the sensor's own
                WatchCGMHost.shared.recheckAcquisition()
                // the watch's own reading may have aged out while the app was suspended
                WatchState.shared.refreshShownReading()
                WatchState.shared.refreshIfNeeded()
            }
        }
    }
}

@MainActor enum WatchBackgroundRefresh {
    private static let interval: TimeInterval = 15 * 60
    private static let settleTimeout: TimeInterval = 5
    private static let settlePoll: TimeInterval = 0.25

    static func schedule() {
        guard !WatchCGMHost.shared.isReadingDirectly else { return }
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: Date(timeIntervalSinceNow: interval),
            userInfo: nil
        ) { error in
            if let error = error {
                WatchLogger.shared.warning(.lifecycle, "Background refresh scheduling failed", error: error)
            }
        }
    }

    static func refresh(_ state: WatchState) async {
        WatchLogger.shared.info(.lifecycle, "Background refresh ran")
        schedule()
        WatchBatteryReport.sendIfChanged()
        await settle(state)
        state.ingestReceivedApplicationContext()
        await settle(state)
    }

    static func settle(_ state: WatchState) async {
        let deadline = Date(timeIntervalSinceNow: settleTimeout)
        repeat {
            do {
                try await Task.sleep(for: .seconds(settlePoll))
            } catch {
                return
            }
        } while state.isAwaitingDelivery && Date() < deadline
    }
}
