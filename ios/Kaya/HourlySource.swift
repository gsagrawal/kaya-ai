import Foundation
import HealthKit
import KayaCore

/// Hourly buckets aligned to local midnight. `HKStatisticsCollectionQuery` merges iPhone and Watch the way
/// the Health app does, so nothing is double counted (spike S5 checks this against the Health app).
struct HourlySource: StreamSource {
    let stream = StreamKind.hourly
    let key = "hourly"
    let health: HealthStore
    let window: Window
    let zone: TimeZone

    private static let sums: [(HourlyMetric, HKQuantityTypeIdentifier, HKUnit)] = [
        (.steps, .stepCount, .count()),
        (.activeEnergy, .activeEnergyBurned, .kilocalorie()),
        (.basalEnergy, .basalEnergyBurned, .kilocalorie()),
    ]

    func page(after anchor: Data?, limit: Int) async throws -> SourcePage {
        var items: [Item] = []
        for (metric, id, unit) in Self.sums {
            try Task.checkCancellation()
            let stats = try await collect(HKQuantityType(id), options: .cumulativeSum)
            for s in stats {
                guard let sum = s.sumQuantity()?.doubleValue(for: unit) else { continue }
                items.append(.hourlySum(metric: metric, start: Timestamp(s.startDate, in: zone), quantity: sum))
            }
        }
        let bpm = HKUnit.count().unitDivided(by: .minute())
        try Task.checkCancellation()
        let heart = try await collect(HKQuantityType(.heartRate), options: [.discreteMin, .discreteAverage, .discreteMax])
        for s in heart {
            guard let lo = s.minimumQuantity()?.doubleValue(for: bpm), let avg = s.averageQuantity()?.doubleValue(for: bpm),
                let hi = s.maximumQuantity()?.doubleValue(for: bpm)
            else { continue }
            items.append(.hourlyHeartRate(start: Timestamp(s.startDate, in: zone), min: lo, avg: avg, max: hi))
        }
        // The server needs the whole window in one request (window-replace), so there is no paging here.
        return SourcePage(items: items, window: window)
    }

    private func collect(_ type: HKQuantityType, options: HKStatisticsOptions) async throws -> [HKStatistics] {
        let window = self.window
        return try await runQuery(on: health.store) { (finish: @escaping @Sendable (Result<[HKStatistics], Error>) -> Void) in
            let query = HKStatisticsCollectionQuery(
                quantityType: type, quantitySamplePredicate: nil, options: options,
                anchorDate: window.from.date, intervalComponents: DateComponents(hour: 1))
            query.initialResultsHandler = { _, collection, error in
                if let error { return finish(.failure(sourceError(error))) }
                var all: [HKStatistics] = []
                // HealthKit also returns the bucket that starts exactly at `to`; the server rejects it.
                collection?.enumerateStatistics(from: window.from.date, to: window.to.date) { stat, _ in
                    if stat.startDate >= window.from.date && stat.startDate < window.to.date { all.append(stat) }
                }
                finish(.success(all))
            }
            return query
        }
    }
}
