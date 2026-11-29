import SwiftUI
import CoreLocation

struct LocationSharingView: View {
    @ObservedObject var model: LocationSharingModel
    @State private var token = ""
    @State private var showSetup = false

    var body: some View {
        Section("Location for your daily review") {
            Text(model.status)
            if let date = model.lastObservedAt { Text("Last observed: \(date.formatted())").font(.caption) }
            if let date = model.lastUploadedAt { Text("Last uploaded: \(date.formatted())").font(.caption) }
            Text("\(model.pendingCount) readings waiting to upload").font(.caption)
            if model.enabled {
                Button("Capture and sync now") { model.captureNow() }.disabled(model.uploading)
                Button("Retry queued uploads") { model.sync(force: true) }.disabled(model.uploading || model.pendingCount == 0)
                if model.authorization == .authorizedWhenInUse {
                    Button("Allow background location") { model.allowBackground() }
                }
                Button("Stop location sharing", role: .destructive) { model.stop() }
            }
            DisclosureGroup("GitHub setup", isExpanded: $showSetup) {
                TextField("owner/repository", text: $model.repository)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Branch", text: $model.branch)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Fine-grained GitHub token", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Select only this private repository and give the token Contents: Read and write. The token is stored in this phone’s Keychain. Leave blank to reuse it.")
                    .font(.caption).foregroundStyle(.secondary)
                Link("Create a GitHub token", destination: URL(string: "https://github.com/settings/personal-access-tokens/new")!)
                Button("Save and start location sharing") { model.connect(token: token); token = "" }
                    .disabled(model.uploading)
                Text("Uploads coordinates, accuracy and timestamps to data/location/<device>/<UTC-day>.json. No calendar or activity data is uploaded. GitHub retains earlier versions in commit history.")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.enabled && model.pendingCount > 0 {
                    Button("Delete queued readings", role: .destructive) { model.deleteQueued() }.disabled(model.uploading)
                }
            }
            Text("About every 15 minutes when iOS delivers fresh locations. Updates can pause or arrive late. Missing readings mean unknown location; the phone is assumed to be with you.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
