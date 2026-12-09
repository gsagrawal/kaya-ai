import Foundation

/// The five streams of the kaya.v1 contract.
public enum StreamKind: String, CaseIterable, Codable, Sendable {
    case hourly, workouts, sleep, quantity
    case bloodPressure = "blood_pressure"
}

public enum HourlyMetric: String, Sendable {
    case steps, activeEnergy = "active_energy", basalEnergy = "basal_energy", heartRate = "heart_rate"
}

public enum QuantityMetric: String, CaseIterable, Sendable {
    case restingHeartRate = "resting_heart_rate", vo2Max = "vo2_max", weight
    case bodyFat = "body_fat", waist
}

public enum SleepStage: String, Sendable {
    case inBed = "in_bed", asleepUnspecified = "asleep_unspecified", awake, core, deep, rem
}

public struct Workout: Equatable, Sendable {
    public var uuid: UUID
    public var activityType: Int
    public var start: Timestamp
    public var end: Timestamp
    public var durationSeconds: Double
    public var distanceMeters: Double?
    public var activeKcal: Double?
    public var totalKcal: Double?
    public var avgHeartRate: Double?
    public var minHeartRate: Double?
    public var maxHeartRate: Double?
    public var met: Double?
    public var isIndoor: Bool?

    public init(
        uuid: UUID, activityType: Int, start: Timestamp, end: Timestamp, durationSeconds: Double,
        distanceMeters: Double? = nil, activeKcal: Double? = nil, totalKcal: Double? = nil,
        avgHeartRate: Double? = nil, minHeartRate: Double? = nil, maxHeartRate: Double? = nil,
        met: Double? = nil, isIndoor: Bool? = nil
    ) {
        self.uuid = uuid; self.activityType = activityType; self.start = start; self.end = end
        self.durationSeconds = durationSeconds; self.distanceMeters = distanceMeters
        self.activeKcal = activeKcal; self.totalKcal = totalKcal; self.avgHeartRate = avgHeartRate
        self.minHeartRate = minHeartRate; self.maxHeartRate = maxHeartRate; self.met = met
        self.isIndoor = isIndoor
    }
}

/// One item of a batch. The encoder writes exactly the fields of the contract and nothing else: there is
/// no field that could carry free text.
public enum Item: Equatable, Sendable {
    case hourlySum(metric: HourlyMetric, start: Timestamp, quantity: Double)
    case hourlyHeartRate(start: Timestamp, min: Double, avg: Double, max: Double)
    case workout(Workout)
    case sleep(uuid: UUID, start: Timestamp, end: Timestamp, stage: SleepStage)
    case quantity(uuid: UUID, metric: QuantityMetric, start: Timestamp, value: Double)
    case bloodPressure(uuid: UUID, start: Timestamp, systolic: Double, diastolic: Double)
    case deleted(uuid: UUID)
}

public struct Window: Equatable, Sendable, Codable {
    public let from: Timestamp
    public let to: Timestamp  // exclusive

    public init(from: Timestamp, to: Timestamp) {
        self.from = from
        self.to = to
    }
}

public struct Batch: Sendable {
    public var clientBatchID: UUID
    public var installationID: UUID
    public var appVersion: String
    public var sentAt: Timestamp
    public var stream: StreamKind
    public var window: Window?  // required for, and only for, the hourly stream
    public var items: [Item]

    public init(
        clientBatchID: UUID = UUID(), installationID: UUID, appVersion: String, sentAt: Timestamp,
        stream: StreamKind, window: Window? = nil, items: [Item]
    ) {
        self.clientBatchID = clientBatchID; self.installationID = installationID
        self.appVersion = appVersion; self.sentAt = sentAt; self.stream = stream
        self.window = window; self.items = items
    }
}
