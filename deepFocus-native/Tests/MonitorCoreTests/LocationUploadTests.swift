import XCTest
@testable import MonitorCore

final class LocationUploadTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func reading(_ offset: TimeInterval = 0) -> LocationReading {
        LocationReading.make(observedAt: now.addingTimeInterval(offset), receivedAt: now.addingTimeInterval(offset + 60),
            latitude: 40.1, longitude: -73.9, accuracy: 100, timeZone: "America/New_York")!
    }
    func testCadenceForceAndOutOfOrder() {
        var queue = LocationOutbox()
        XCTAssertTrue(queue.record(reading()))
        XCTAssertFalse(queue.record(reading(899)))
        XCTAssertTrue(queue.record(reading(900)))
        XCTAssertFalse(queue.record(reading(100), force: true))
        XCTAssertTrue(queue.record(reading(910), force: true))
        XCTAssertEqual(queue.pending.count, 3)
    }
    func testLateObservationKeepsItsOriginalTimeAndInvalidFixesRejected() {
        let delayed = LocationReading.make(observedAt: now.addingTimeInterval(-3600), receivedAt: now,
                                          latitude: 40, longitude: -74, accuracy: 100)
        XCTAssertEqual(delayed?.observedAt, now.addingTimeInterval(-3600))
        for (lat, lon, accuracy) in [(91.0, 0.0, 10.0), (0, 181, 10), (.nan, 0, 10), (0, 0, -1), (0, 0, .infinity)] {
            XCTAssertNil(LocationReading.make(observedAt: now, receivedAt: now, latitude: lat, longitude: lon, accuracy: accuracy))
        }
        XCTAssertNil(LocationReading.make(observedAt: now.addingTimeInterval(1), receivedAt: now, latitude: 0, longitude: 0, accuracy: 1))
    }
    func testDurableQueueRoundTripAcknowledgesOnlyUploadedSnapshot() throws {
        var queue = LocationOutbox()
        let first = reading()
        _ = queue.record(first)
        let bytes = try LocationJSON.encoder.encode(queue)
        queue = try LocationJSON.decoder.decode(LocationOutbox.self, from: bytes)
        _ = queue.record(reading(900))
        queue.acknowledge([first.id], at: now)
        XCTAssertEqual(queue.pending.count, 1)
        XCTAssertEqual(queue.pending[0].observedAt, now.addingTimeInterval(900))
    }
    func testFractionalTimestampsAreStableAcrossRetry() throws {
        let first = reading(0.123456)
        XCTAssertEqual(first, try LocationJSON.decoder.decode(LocationReading.self, from: LocationJSON.encoder.encode(first)))
    }
    func testUTCDayDoesNotDependOnPhoneTimeZone() {
        let sample = LocationReading.make(observedAt: Date(timeIntervalSince1970: 0), receivedAt: now,
            latitude: 0, longitude: 0, accuracy: 5, timeZone: "America/New_York")!
        XCTAssertEqual(sample.utcDay, "1970-01-01")
    }
    func testMergeIsIdempotentAndRejectsWrongDay() throws {
        let first = reading()
        let day = LocationDay(deviceID: UUID(), utcDay: first.utcDay, uploadedAt: now, observations: [first])
        XCTAssertEqual(try day.merging([first], at: now).observations, [first])
        XCTAssertThrowsError(try day.merging([reading(86400)], at: now))
    }
    func testPrivateRepositoryRequiredBeforeCoordinatesAreSent() async throws {
        var calls = 0
        let client = GitHubLocationUpload { request in
            calls += 1
            XCTAssertNil(request.httpBody)
            return self.response(request, 200, ["private": false])
        }
        do { try await client.upload(readings: [reading()], deviceID: UUID(), destination: .cursorSkills, token: "test"); XCTFail() }
        catch LocationUploadError.privateRepositoryRequired {} catch { XCTFail("Unexpected error") }
        XCTAssertEqual(calls, 1)
    }
    func testCreateAndConflictRetryMergeWithoutLosingRemoteReading() async throws {
        let device = UUID(), existing = reading(), incoming = reading(900)
        let remote = LocationDay(deviceID: device, utcDay: existing.utcDay, uploadedAt: now, observations: [existing])
        let encoded = try LocationJSON.encoder.encode(remote).base64EncodedString()
        var calls = 0
        let client = GitHubLocationUpload { request in
            calls += 1
            switch calls {
            case 1: return self.response(request, 200, ["private": true])
            case 2: return self.response(request, 404, [:])
            case 3: return self.response(request, 409, [:])
            case 4: return self.response(request, 200, ["sha": "new-sha", "content": encoded, "encoding": "base64"])
            case 5:
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
                XCTAssertEqual(body["sha"] as? String, "new-sha")
                let merged = try LocationJSON.decoder.decode(LocationDay.self, from: Data(base64Encoded: body["content"] as! String)!)
                XCTAssertEqual(Set(merged.observations.map(\.id)), [existing.id, incoming.id])
                return self.response(request, 200, [:])
            default: XCTFail(); return self.response(request, 500, [:])
            }
        }
        try await client.upload(readings: [incoming], deviceID: device, destination: .cursorSkills, token: "test")
        XCTAssertEqual(calls, 5)
    }
    func testSuccessfulButUnacknowledgedUploadDoesNotCreateAnotherCommit() async throws {
        let device = UUID(), first = reading()
        let day = LocationDay(deviceID: device, utcDay: first.utcDay, uploadedAt: now, observations: [first])
        let encoded = try LocationJSON.encoder.encode(day).base64EncodedString()
        var calls = 0
        let client = GitHubLocationUpload { request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "GET")
            return self.response(request, 200, calls == 1 ? ["private": true] : ["sha": "existing", "content": encoded, "encoding": "base64"])
        }
        try await client.upload(readings: [first], deviceID: device, destination: .cursorSkills, token: "test")
        XCTAssertEqual(calls, 2)
    }
    func testAuthenticationFailureRetainsQueue() async throws {
        var queue = LocationOutbox()
        _ = queue.record(reading())
        let client = GitHubLocationUpload { request in self.response(request, 401, [:]) }
        do {
            try await client.upload(readings: queue.pending, deviceID: queue.deviceID, destination: .cursorSkills, token: "expired")
            queue.acknowledge(Set(queue.pending.map(\.id)), at: now)
            XCTFail()
        } catch LocationUploadError.http(401) {} catch { XCTFail() }
        XCTAssertEqual(queue.pending.count, 1)
    }
    func testMalformedExistingFileIsNeverOverwritten() async throws {
        var calls = 0
        let client = GitHubLocationUpload { request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "GET")
            return self.response(request, 200, calls == 1 ? ["private": true] : ["sha": "bad", "content": "e30=", "encoding": "base64"])
        }
        do { try await client.upload(readings: [reading()], deviceID: UUID(), destination: .cursorSkills, token: "test"); XCTFail() }
        catch { XCTAssertEqual(calls, 2) }
    }
    private func response(_ request: URLRequest, _ code: Int, _ object: [String: Any]) -> (Data, HTTPURLResponse) {
        (try! JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
}
