import Foundation
import CoreLocation
import Combine
import Network
import Security
import UIKit

/// Single-phone beta: Core Location -> durable outbox -> private GitHub daily JSON.
final class LocationSharingModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = LocationSharingModel()
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "locationSharingEnabled")
    @Published private(set) var pendingCount = 0
    @Published private(set) var lastObservedAt: Date?
    @Published private(set) var lastUploadedAt: Date?
    @Published private(set) var status = "Location sharing is off."
    @Published private(set) var authorization = CLAuthorizationStatus.notDetermined
    @Published private(set) var uploading = false
    @Published var repository: String
    @Published var branch: String
    private var manager = CLLocationManager()
    private var outbox = LocationOutbox()
    private var destination: LocationDestination
    private var task: Task<Void, Never>?
    private var lastAttempt: Date?
    private var captureNext = false
    private var storageReady = false
    private var network = NWPathMonitor()
    private var wasOnline = false
    private var timer: Timer?
    private let file: URL

    override init() {
        destination = UserDefaults.standard.data(forKey: "locationDestination").flatMap {
            try? JSONDecoder().decode(LocationDestination.self, from: $0)
        } ?? .cursorSkills
        repository = destination.repository
        branch = destination.branch
        file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocationOutbox.json")
        super.init()
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                outbox = try LocationJSON.decoder.decode(LocationOutbox.self, from: Data(contentsOf: file))
            }
            storageReady = true
        } catch {
            // Never overwrite a corrupt or temporarily protected outbox with an empty one.
            status = "Cannot open saved readings. Unlock the phone and reopen Deep Focus."
        }
        refreshCounts()
        manager.delegate = self
        authorization = manager.authorizationStatus
        configureCapture()
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            DispatchQueue.main.async {
                guard let self else { return }
                let restored = online && !self.wasOnline
                self.wasOnline = online
                if restored { self.sync(force: true) }
            }
        }
        network.start(queue: DispatchQueue(label: "DeepFocus.LocationNetwork"))
        // Opportunistic foreground retries. This is not a background scheduling guarantee.
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.sync() }
    }

    func connect(token: String) {
        let selected = LocationDestination(repository: repository.trimmingCharacters(in: .whitespacesAndNewlines),
                                           branch: branch.trimmingCharacters(in: .whitespacesAndNewlines))
        do {
            try selected.validate()
            guard !uploading else { return }
            // Do not replace credentials for a different destination while records are queued.
            guard outbox.pending.isEmpty || selected == destination else {
                status = "Sync or delete queued readings before changing the destination."
                return
            }
            if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try LocationToken.save(token.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard LocationToken.read() != nil else { throw LocationUploadError.configuration }
            destination = selected
            UserDefaults.standard.set(try JSONEncoder().encode(selected), forKey: "locationDestination")
            enabled = true
            UserDefaults.standard.set(true, forKey: "locationSharingEnabled")
            if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
            else if manager.authorizationStatus == .authorizedWhenInUse { manager.requestAlwaysAuthorization() }
            configureCapture()
            sync(force: true)
        } catch { status = error.localizedDescription }
    }

    func allowBackground() { manager.requestAlwaysAuthorization() }

    func stop() {
        enabled = false
        UserDefaults.standard.set(false, forKey: "locationSharingEnabled")
        task?.cancel()
        manager.stopUpdatingLocation()
        manager.stopMonitoringSignificantLocationChanges()
        manager.delegate = nil
        manager = CLLocationManager() // Reject late callbacks from the stopped generation.
        manager.delegate = self
        captureNext = false
        status = "Stopped. Queued readings stay on this phone until you resume."
    }

    func deleteQueued() {
        guard !enabled, !uploading else { return }
        let previous = outbox
        outbox.pending.removeAll()
        do { try persist(); status = "Queued readings deleted. Existing GitHub history is unchanged." }
        catch { outbox = previous; status = "Could not delete queued readings." }
        refreshCounts()
    }

    func foreground() {
        configureCapture()
        sync(force: true)
    }

    func captureNow() {
        guard enabled, storageReady else { return }
        captureNext = true
        configureCapture()
    }

    private func configureCapture() {
        authorization = manager.authorizationStatus
        guard enabled, storageReady else { return }
        guard authorization == .authorizedAlways || authorization == .authorizedWhenInUse else {
            manager.stopUpdatingLocation()
            manager.stopMonitoringSignificantLocationChanges()
            status = "Allow location access in iOS Settings to collect readings."
            return
        }
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = true
        manager.allowsBackgroundLocationUpdates = authorization == .authorizedAlways
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        if authorization == .authorizedAlways { manager.startMonitoringSignificantLocationChanges() }
        status = authorization == .authorizedAlways
            ? "Collecting in the background when iOS delivers updates; aiming for 15-minute samples."
            : "Collecting while in use. Allow Always access for background delivery."
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === self.manager else { return }
        configureCapture()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, enabled, storageReady,
              manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse else { return }
        let now = Date()
        let requestedNow = captureNext
        for location in locations.sorted(by: { $0.timestamp < $1.timestamp }) {
            guard let reading = LocationReading.make(observedAt: location.timestamp, receivedAt: now,
                latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                accuracy: location.horizontalAccuracy) else { continue }
            let previous = outbox
            if outbox.record(reading, force: captureNext) {
                do { try persist(); captureNext = false }
                catch { outbox = previous; status = "Could not save a location reading; it was not uploaded." }
            }
        }
        refreshCounts()
        sync(force: requestedNow)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === self.manager, enabled else { return }
        status = "Waiting for a location fix. Saved readings remain queued."
        sync()
    }

    func sync(force: Bool = false) {
        guard enabled, storageReady, !uploading, !outbox.pending.isEmpty else { return }
        guard force || lastAttempt.map({ Date().timeIntervalSince($0) >= 900 }) ?? true else { return }
        guard let token = LocationToken.read() else { status = "Enter a GitHub token to upload queued readings."; return }
        lastAttempt = Date()
        uploading = true
        let selected = destination
        // Snapshot only: observations collected during the upload must remain queued.
        let snapshot = outbox.pending
        let deviceID = outbox.deviceID
        var backgroundID = UIBackgroundTaskIdentifier.invalid
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Location JSON upload") { [weak self] in
            self?.task?.cancel()
            if backgroundID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundID)
                backgroundID = .invalid
            }
        }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.uploading = false
                self.task = nil
                if backgroundID != .invalid { UIApplication.shared.endBackgroundTask(backgroundID); backgroundID = .invalid }
            }
            do {
                let uploader = GitHubLocationUpload()
                for day in Set(snapshot.map(\.utcDay)).sorted() {
                    try Task.checkCancellation()
                    let readings = snapshot.filter { $0.utcDay == day }
                    try await uploader.upload(readings: readings, deviceID: deviceID, destination: selected, token: token)
                    try Task.checkCancellation()
                    let previous = self.outbox
                    self.outbox.acknowledge(Set(readings.map(\.id)), at: Date())
                    do { try self.persist() }
                    catch { self.outbox = previous; throw error }
                    self.refreshCounts()
                }
                self.status = "Location JSON uploaded to your private repository."
            } catch is CancellationError {
                self.status = self.enabled ? "Upload interrupted. Saved readings will retry." : "Stopped. Saved readings remain queued."
            } catch {
                // Do not print request bodies, coordinates, credentials, or server response text.
                self.status = (error as? LocationUploadError)?.localizedDescription ?? "Upload unavailable. Saved readings will retry on connection, location delivery, or app open."
            }
        }
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocationJSON.encoder.encode(outbox).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var url = file
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func refreshCounts() {
        pendingCount = outbox.pending.count
        lastObservedAt = outbox.lastObservedAt
        lastUploadedAt = outbox.lastUploadedAt
    }
}

private enum LocationToken {
    static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.timeowilliams.DeepFocusCompanion.location",
        kSecAttrAccount as String: "github"]
    static func save(_ token: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var result = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw LocationUploadError.configuration }
    }
    static func read() -> String? {
        var item: CFTypeRef?
        let lookup = query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { _, new in new }
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

final class LocationAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Also initialize on a location-triggered background relaunch without a visible scene.
        _ = LocationSharingModel.shared
        return true
    }
}
