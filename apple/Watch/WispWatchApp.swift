import SwiftUI
import WatchKit

@main
struct WispWatchApp: App {
    @StateObject private var model = WatchModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            AnswerListView()
                .environmentObject(model)
                .environmentObject(model.store)
                .environmentObject(model.loader)
                .onAppear { WatchSession.shared.activate(model: model) }
        }
        .onChange(of: scenePhase) { _, phase in
            // Primary delivery path: every activation pulls the feed directly from the Mac.
            if phase == .active {
                let stale = (model.store.flags.lastSync ?? .distantPast) < Date().addingTimeInterval(-3600)
                Task { await model.refresh(full: stale) }
            }
        }
        // Keeps the app alive while WatchConnectivity hands over pushed answers in the background.
        .backgroundTask(.watchConnectivity) {
            await MainActor.run { WatchSession.shared.activate(model: model) }
            while WatchSession.shared.hasPendingContent {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
}
