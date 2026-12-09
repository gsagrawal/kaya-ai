import Foundation

/// Encodes a Batch as kaya.v1 JSON (docs/05-ingestion-design.md section 2).
public enum PayloadEncoder {
    public static let schema = "kaya.v1"

    public static func encode(_ batch: Batch) throws -> Data {
        try JSONSerialization.data(withJSONObject: object(batch), options: [.sortedKeys])
    }

    /// The batch as a JSON-compatible dictionary (also what the fixture tests compare).
    public static func object(_ batch: Batch) -> [String: Any] {
        var body: [String: Any] = [
            "schema": schema,
            "client_batch_id": id(batch.clientBatchID),
            "installation_id": id(batch.installationID),
            "app_version": batch.appVersion,
            "sent_at": batch.sentAt.iso8601,
            "stream": batch.stream.rawValue,
            "items": batch.items.map(object),
        ]
        if let window = batch.window {
            body["window"] = ["from": window.from.iso8601, "to": window.to.iso8601]
        }
        return body
    }

    static func id(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }

    static func object(_ item: Item) -> [String: Any] {
        switch item {
        case let .hourlySum(metric, start, quantity):
            return ["metric": metric.rawValue, "start": start.iso8601, "qty": quantity]
        case let .hourlyHeartRate(start, min, avg, max):
            return ["metric": HourlyMetric.heartRate.rawValue, "start": start.iso8601,
                    "min": min, "avg": avg, "max": max]
        case let .workout(w):
            var out: [String: Any] = [
                "uuid": id(w.uuid), "activity_type": w.activityType, "start": w.start.iso8601,
                "end": w.end.iso8601, "duration_s": w.durationSeconds,
            ]
            out["distance_m"] = w.distanceMeters
            out["active_kcal"] = w.activeKcal
            out["total_kcal"] = w.totalKcal
            out["avg_hr"] = w.avgHeartRate
            out["min_hr"] = w.minHeartRate
            out["max_hr"] = w.maxHeartRate
            out["met"] = w.met
            out["is_indoor"] = w.isIndoor
            return out
        case let .sleep(uuid, start, end, stage):
            return ["uuid": id(uuid), "start": start.iso8601, "end": end.iso8601, "stage": stage.rawValue]
        case let .quantity(uuid, metric, start, value):
            return ["uuid": id(uuid), "metric": metric.rawValue, "start": start.iso8601, "value": value]
        case let .bloodPressure(uuid, start, systolic, diastolic):
            return ["uuid": id(uuid), "start": start.iso8601, "systolic": systolic, "diastolic": diastolic]
        case let .deleted(uuid):
            return ["uuid": id(uuid), "deleted": true]
        }
    }
}
