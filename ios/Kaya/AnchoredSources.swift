import Foundation
import HealthKit
import KayaCore

/// What one anchored query returned.
private struct Changes: @unchecked Sendable {  // HKSample is immutable
    var samples: [HKSample]
    var deleted: [UUID]
    var anchor: HKQueryAnchor?
}

private func archive(_ anchor: HKQueryAnchor?) -> Data? {
    anchor.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
}

private func unarchive(_ data: Data?) -> HKQueryAnchor? {
    data.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0) }
}

/// Shared by every anchored stream; subclasses only turn samples into items.
class AnchoredSource: StreamSource, @unchecked Sendable {
    let stream: StreamKind
    let key: String
    let health: HealthStore
    let zone: TimeZone
    private let sampleType: HKSampleType

    init(stream: StreamKind, key: String, sampleType: HKSampleType, health: HealthStore, zone: TimeZone) {
        self.stream = stream; self.key = key; self.sampleType = sampleType; self.health = health; self.zone = zone
    }

    /// Samples older than this many days are never sent, on the first read or later: the design limits history to
    /// 90 days (docs/11 §4), and "All Recorded Data" access would otherwise upload everything the phone holds.
    static let historyDays = 90

    /// The rolling cutoff. Applied to each sample's start date after the query, never as a query predicate:
    /// HKAnchoredObjectQuery applies its predicate to deletions too, so a sample uploaded at 89 days and deleted
    /// at 91 days would never have its deletion sent. Samples are filtered; deletions always pass.
    private static func cutoff() -> Date {
        Calendar.current.date(byAdding: .day, value: -historyDays, to: Date()) ?? .distantPast
    }

    func items(for sample: HKSample) async -> [Item] { [] }

    func page(after anchor: Data?, limit: Int) async throws -> SourcePage {
        let changes = try await query(unarchive(anchor), limit: limit)
        let cutoff = Self.cutoff()
        var items = changes.deleted.map { Item.deleted(uuid: $0) }
        // A page may hold only too-old samples: it then has no items but still carries an anchor and hasMore,
        // and the engine advances past it without sending.
        for sample in changes.samples where sample.startDate >= cutoff { items += await self.items(for: sample) }
        return SourcePage(
            items: items, anchor: archive(changes.anchor),
            hasMore: changes.samples.count + changes.deleted.count >= limit)
    }

    private func query(_ anchor: HKQueryAnchor?, limit: Int) async throws -> Changes {
        let type = sampleType
        return try await runQuery(on: health.store) { finish in
            HKAnchoredObjectQuery(type: type, predicate: nil, anchor: anchor, limit: limit) {
                _, samples, deleted, newAnchor, error in
                if let error { return finish(.failure(sourceError(error))) }
                finish(.success(Changes(
                    samples: samples ?? [], deleted: (deleted ?? []).map(\.uuid), anchor: newAnchor)))
            }
        }
    }
}

final class QuantitySource: AnchoredSource, @unchecked Sendable {
    private let metric: QuantityMetric
    private let unit: HKUnit
    private let scale: Double

    /// The HealthKit identifier, unit and scale of each contract metric (kg, percent, cm, bpm, mL/kg·min).
    static func all(health: HealthStore, zone: TimeZone) -> [QuantitySource] {
        let spec: [(QuantityMetric, HKQuantityTypeIdentifier, HKUnit, Double)] = [
            (.restingHeartRate, .restingHeartRate, .count().unitDivided(by: .minute()), 1),
            (.vo2Max, .vo2Max, HKUnit(from: "mL/(kg*min)"), 1),
            (.weight, .bodyMass, .gramUnit(with: .kilo), 1),
            (.bodyFat, .bodyFatPercentage, .percent(), 100),  // HealthKit stores a fraction
            (.waist, .waistCircumference, .meterUnit(with: .centi), 1),
        ]
        return spec.map { metric, id, unit, scale in
            QuantitySource(metric: metric, type: HKQuantityType(id), unit: unit, scale: scale, health: health, zone: zone)
        }
    }

    private init(metric: QuantityMetric, type: HKQuantityType, unit: HKUnit, scale: Double, health: HealthStore, zone: TimeZone) {
        self.metric = metric; self.unit = unit; self.scale = scale
        super.init(stream: .quantity, key: "quantity.\(metric.rawValue)", sampleType: type, health: health, zone: zone)
    }

    override func items(for sample: HKSample) async -> [Item] {
        guard let q = sample as? HKQuantitySample else { return [] }
        return [.quantity(uuid: q.uuid, metric: metric, start: Timestamp(q.startDate, in: zone),
                          value: q.quantity.doubleValue(for: unit) * scale)]
    }
}

final class SleepSource: AnchoredSource, @unchecked Sendable {
    init(health: HealthStore, zone: TimeZone) {
        super.init(stream: .sleep, key: "sleep", sampleType: HKCategoryType(.sleepAnalysis), health: health, zone: zone)
    }

    override func items(for sample: HKSample) async -> [Item] {
        guard let c = sample as? HKCategorySample, let value = HKCategoryValueSleepAnalysis(rawValue: c.value),
            let stage = Self.stage(value)
        else { return [] }
        return [.sleep(uuid: c.uuid, start: Timestamp(c.startDate, in: zone), end: Timestamp(c.endDate, in: zone), stage: stage)]
    }

    private static func stage(_ value: HKCategoryValueSleepAnalysis) -> SleepStage? {
        switch value {
        case .inBed: .inBed
        case .asleepUnspecified: .asleepUnspecified
        case .awake: .awake
        case .asleepCore: .core
        case .asleepDeep: .deep
        case .asleepREM: .rem
        @unknown default: nil
        }
    }
}

final class BloodPressureSource: AnchoredSource, @unchecked Sendable {
    init(health: HealthStore, zone: TimeZone) {
        super.init(stream: .bloodPressure, key: "blood_pressure", sampleType: HKCorrelationType(.bloodPressure), health: health, zone: zone)
    }

    override func items(for sample: HKSample) async -> [Item] {
        guard let c = sample as? HKCorrelation else { return [] }
        let mmHg = HKUnit.millimeterOfMercury()
        func value(_ id: HKQuantityTypeIdentifier) -> Double? {
            (c.objects(for: HKQuantityType(id)).first as? HKQuantitySample)?.quantity.doubleValue(for: mmHg)
        }
        guard let sys = value(.bloodPressureSystolic), let dia = value(.bloodPressureDiastolic) else { return [] }
        return [.bloodPressure(uuid: c.uuid, start: Timestamp(c.startDate, in: zone), systolic: sys, diastolic: dia)]
    }
}

/// Workouts: only numbers and the activity type leave the phone. Names, sources and metadata are never read,
/// except the two booleans/numbers the contract names (indoor flag, average METs).
final class WorkoutSource: AnchoredSource, @unchecked Sendable {
    init(health: HealthStore, zone: TimeZone) {
        super.init(stream: .workouts, key: "workouts", sampleType: HKObjectType.workoutType(), health: health, zone: zone)
    }

    /// Distance is recorded under a different type per activity; take whichever the workout has.
    private static func distance(of w: HKWorkout) -> Double? {
        [HKQuantityTypeIdentifier.distanceWalkingRunning, .distanceCycling, .distanceSwimming]
            .lazy.compactMap { w.statistics(for: HKQuantityType($0))?.sumQuantity()?.doubleValue(for: .meter()) }.first
    }

    override func items(for sample: HKSample) async -> [Item] {
        guard let w = sample as? HKWorkout else { return [] }
        let kcal = HKUnit.kilocalorie(), bpm = HKUnit.count().unitDivided(by: .minute())
        let active = w.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?.doubleValue(for: kcal)
        let basal = w.statistics(for: HKQuantityType(.basalEnergyBurned))?.sumQuantity()?.doubleValue(for: kcal)
        let heart = w.statistics(for: HKQuantityType(.heartRate))
        let met = (w.metadata?[HKMetadataKeyAverageMETs] as? HKQuantity)?.doubleValue(for: HKUnit(from: "kcal/(kg*hr)"))
        let indoor = (w.metadata?[HKMetadataKeyIndoorWorkout] as? NSNumber)?.boolValue
        return [.workout(Workout(
            uuid: w.uuid, activityType: Int(w.workoutActivityType.rawValue),
            start: Timestamp(w.startDate, in: zone), end: Timestamp(w.endDate, in: zone),
            durationSeconds: w.duration,
            distanceMeters: Self.distance(of: w),
            activeKcal: active, totalKcal: active.map { $0 + (basal ?? 0) },
            avgHeartRate: heart?.averageQuantity()?.doubleValue(for: bpm),
            minHeartRate: heart?.minimumQuantity()?.doubleValue(for: bpm),
            maxHeartRate: heart?.maximumQuantity()?.doubleValue(for: bpm),
            met: met, isIndoor: indoor))]
    }
}
