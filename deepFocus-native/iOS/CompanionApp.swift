import SwiftUI

@main
@MainActor
struct CompanionApp: App {
    @UIApplicationDelegateAdaptor(LocationAppDelegate.self) private var appDelegate
    @StateObject private var sharing = LocationSharingModel.shared
    @StateObject private var model = CompanionModel()
    @StateObject private var calendars = CalendarWorkspace()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            CompanionView(model: model, store: model.store, calendars: calendars, sharing: sharing)
                .task { calendars.attach(to: model.store) }
        }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { model.store.save() } else { calendars.refresh(); sharing.foreground() }
            }
    }
}
