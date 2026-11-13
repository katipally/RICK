import Foundation
import GRDB
import HealthKit
import RHome
import Security

/// Daily steps, time asleep and workouts, from HealthKit, kept as one row per day. HealthKit exists on macOS 13 and later, but it answers only a build signed with the
/// HealthKit entitlement and only on a Mac whose Health data is available, so both are checked and a build without them reports the source as unavailable.
struct HealthIndexer: Sendable {
    static let entitlement = "com.apple.developer.healthkit"
    /// Days re-read on every pass, since steps and sleep for the last days are still arriving from other devices.
    static let recentDays = 3

    let database: SourceDatabase

    /// Nil when Health can work here, else why not.
    static var unavailableReason: String? {
        guard let task = SecTaskCreateFromSelf(nil), SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) as? Bool == true else {
            return String(localized: "This build of Rick is not signed for Health.")
        }
        return HKHealthStore.isHealthDataAvailable() ? nil : String(localized: "This Mac has no Health data.")
    }

    private static var steps: HKQuantityType { HKQuantityType(.stepCount) }
    private static var sleep: HKCategoryType { HKCategoryType(.sleepAnalysis) }
    private static var types: Set<HKObjectType> { [steps, sleep, .workoutType()] }

    /// Raises macOS's own Health sheet. Throws when the person closes it or Health is not available.
    func requestAccess() async throws {
        try await HKHealthStore().requestAuthorization(toShare: [], read: Self.types)
        try await database.setCursor("health:asked", 1)
    }

    /// Reads the days from `since` through today and replaces their rows. Three queries however many days, so O(days) to store.
    func run(since: Date, calendar: Calendar = .autoupdatingCurrent) async throws {
        let store = HKHealthStore()
        let start = calendar.startOfDay(for: since), end = Date.now
        let window = HKQuery.predicateForSamples(withStart: start, end: end)
        var days: [Date: (steps: Int, sleep: Int, workouts: Int, workoutMinutes: Int)] = [:]

        let counted = HKStatisticsCollectionQueryDescriptor(predicate: .quantitySample(type: Self.steps, predicate: window), options: .cumulativeSum, anchorDate: start, intervalComponents: DateComponents(day: 1))
        try await counted.result(for: store).enumerateStatistics(from: start, to: end) { statistics, _ in
            days[statistics.startDate, default: (0, 0, 0, 0)].steps = Int(statistics.sumQuantity()?.doubleValue(for: .count()) ?? 0)
        }

        let asleep = Set(HKCategoryValueSleepAnalysis.allAsleepValues.map(\.rawValue))
        let slept = HKSampleQueryDescriptor(predicates: [.categorySample(type: Self.sleep, predicate: window)], sortDescriptors: [], limit: nil)
        // A night belongs to the day it ends on.
        for sample in try await slept.result(for: store) where asleep.contains(sample.value) {
            days[calendar.startOfDay(for: sample.endDate), default: (0, 0, 0, 0)].sleep += Int(sample.endDate.timeIntervalSince(sample.startDate) / 60)
        }

        let moved = HKSampleQueryDescriptor(predicates: [.workout(window)], sortDescriptors: [], limit: nil)
        for workout in try await moved.result(for: store) {
            let key = calendar.startOfDay(for: workout.startDate)
            days[key, default: (0, 0, 0, 0)].workouts += 1
            days[key, default: (0, 0, 0, 0)].workoutMinutes += Int(workout.duration / 60)
        }

        try await database.writer.write { [days] db in
            for (day, total) in days {
                try db.execute(sql: """
                    INSERT INTO health_days (day, steps, sleep_minutes, workouts, workout_minutes) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (day) DO UPDATE SET steps = excluded.steps, sleep_minutes = excluded.sleep_minutes, workouts = excluded.workouts, workout_minutes = excluded.workout_minutes
                    """, arguments: [SourceDatabase.seconds(day), total.steps, total.sleep, total.workouts, total.workoutMinutes])
            }
        }
    }
}
