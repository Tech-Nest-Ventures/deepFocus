import Foundation

/// Phone observations only. No calendar contents, activity labels, or inferred presence.
struct LocationReading: Codable, Equatable, Identifiable {
    let id: UUID
    let observedAt: Date
    let receivedAt: Date
    let latitude: Double
    let longitude: Double
    let accuracyMeters: Double
    let timeZone: String

    static func make(observedAt: Date, receivedAt: Date, latitude: Double,
                     longitude: Double, accuracy: Double, timeZone: String = TimeZone.current.identifier) -> Self? {
        guard observedAt.timeIntervalSince1970.isFinite, receivedAt.timeIntervalSince1970.isFinite,
              observedAt <= receivedAt,
              latitude.isFinite, longitude.isFinite, accuracy.isFinite, accuracy >= 0,
              (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        return Self(id: UUID(), observedAt: Date(timeIntervalSince1970: floor(observedAt.timeIntervalSince1970)),
                    receivedAt: Date(timeIntervalSince1970: floor(receivedAt.timeIntervalSince1970)),
                    latitude: latitude, longitude: longitude, accuracyMeters: accuracy, timeZone: timeZone)
    }

    var utcDay: String { String(LocationJSON.dateString(observedAt).prefix(10)) }
}

enum LocationJSON {
    static func dateString(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

struct LocationDay: Codable, Equatable {
    var schemaVersion = 1
    let deviceID: UUID
    let utcDay: String
    var uploadedAt: Date
    var observations: [LocationReading]

    func merging(_ readings: [LocationReading], at now: Date) throws -> Self {
        guard schemaVersion == 1, observations.allSatisfy({ $0.utcDay == utcDay }),
              readings.allSatisfy({ $0.utcDay == utcDay }) else { throw LocationUploadError.invalidFile }
        var records = [UUID: LocationReading]()
        for reading in observations + readings {
            if let previous = records[reading.id], previous != reading { throw LocationUploadError.invalidFile }
            records[reading.id] = reading
        }
        return Self(deviceID: deviceID, utcDay: utcDay, uploadedAt: now,
                    observations: records.values.sorted {
                        $0.observedAt == $1.observedAt ? $0.id.uuidString < $1.id.uuidString : $0.observedAt < $1.observedAt
                    })
    }
}

struct LocationOutbox: Codable {
    var deviceID = UUID()
    var pending: [LocationReading] = []
    var lastObservedAt: Date?
    var lastUploadedAt: Date?

    mutating func record(_ reading: LocationReading, force: Bool = false) -> Bool {
        if let lastObservedAt {
            guard reading.observedAt > lastObservedAt,
                  force || reading.observedAt.timeIntervalSince(lastObservedAt) >= 15 * 60 else { return false }
        }
        pending.append(reading)
        lastObservedAt = reading.observedAt
        return true
    }

    mutating func acknowledge(_ ids: Set<UUID>, at now: Date) {
        pending.removeAll { ids.contains($0.id) }
        lastUploadedAt = now
    }
}
