import Foundation
import HealthKit
import KayaCore

/// Everything that touches HealthKit. Read-only: the app requests no write access (docs/11 §3).
/// NOTE: this file could not be compiled in the authoring environment (HealthKit exists only on Apple
/// platforms). Build it in Xcode and fix any API drift first.
final class HealthStore: @unchecked Sendable {
    let store = HKHealthStore()

    static func quantity(_ id: HKQuantityTypeIdentifier) -> HKQuantityType { HKQuantityType(id) }

    /// The complete set of readable types. Blood pressure is read through its correlation.
    static var readTypes: Set<HKObjectType> {
        [
            quantity(.stepCount), quantity(.activeEnergyBurned), quantity(.basalEnergyBurned),
            quantity(.heartRate), quantity(.restingHeartRate), quantity(.vo2Max), quantity(.bodyMass),
            quantity(.bodyFatPercentage), quantity(.waistCircumference),
            quantity(.bloodPressureSystolic), quantity(.bloodPressureDiastolic),
            HKCategoryType(.sleepAnalysis), HKObjectType.workoutType(),
        ]
    }

    func requestAuthorization() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        try await store.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    /// Hourly delivery on every type, so HealthKit can wake the app. Reports whether it was accepted;
    /// on a free Personal Team this may fail (spike S1), in which case the app syncs on launch only.
    /// `onChange` receives the observer's completion handler and must call it once the work is finished:
    /// until then iOS keeps the app running, and calling it early lets iOS suspend the app mid-sync.
    func enableBackgroundDelivery(onChange: @escaping @Sendable (_ done: @escaping @Sendable () -> Void) -> Void) async -> Bool {
        var enabled = true
        for type in Self.readTypes {
            do {
                try await store.enableBackgroundDelivery(for: type, frequency: .hourly)
                let observer = HKObserverQuery(sampleType: type as! HKSampleType, predicate: nil) { _, done, error in
                    let finish = Completion(done)
                    if error == nil { onChange { finish.call() } } else { finish.call() }
                }
                store.execute(observer)
            } catch {
                enabled = false
            }
        }
        return enabled
    }

    /// Earliest and count of visible samples per type: how the status screen tells "no data" from "denied".
    func visibility(of type: HKSampleType) async -> (count: Int, earliest: Date?) {
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type, predicate: nil, limit: 1,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, _ in
                continuation.resume(returning: (samples?.count ?? 0, samples?.first?.startDate))
            }
            store.execute(query)
        }
    }
}

/// HealthKit's completion handler is not Sendable, but it is safe to call once from any thread.
private struct Completion: @unchecked Sendable {
    let call: () -> Void
    init(_ call: @escaping () -> Void) { self.call = call }
}

/// Maps HealthKit's "protected data unavailable" error to the engine's non-error state.
func sourceError(_ error: Error) -> Error {
    if let hk = error as? HKError, hk.code == .errorDatabaseInaccessible { return SourceError.deviceLocked }
    return error
}
