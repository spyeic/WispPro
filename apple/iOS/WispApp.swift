import SwiftUI
import UIKit
import BackgroundTasks
import UserNotifications

@main
struct WispApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = PhoneModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Before anything touches the stores (a -WispReset must happen first).
        DebugHooks.applyLaunchSettings()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.store)
                .environmentObject(model.loader)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                model.enterForeground()
                Task { await model.reconcile() }
            case .background:
                model.leaveForeground()
                AppDelegate.scheduleRefresh()
            default:
                // Inactive (app switcher, Control Center, on the way to locking): no foreground poll.
                model.leaveForeground()
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var refreshIdentifier: String { (Bundle.main.bundleIdentifier ?? "dev.wisp.Wisp") + ".refresh" }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Recreate the background session first so pending upload/wait events are delivered.
        BackgroundTransfer.shared.resume()
        PhoneWatchLink.shared.activate()
        UNUserNotificationCenter.current().delegate = self
        if !DemoMode.isOn { Notifier.requestAuthorization() }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshIdentifier, using: nil) { task in
            Self.handleRefresh(task)
        }
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundTransfer.shared.backgroundCompletionHandler = completionHandler
        _ = BackgroundTransfer.shared.session
    }

    // MARK: BGAppRefreshTask (weak extra)

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func handleRefresh(_ task: BGTask) {
        scheduleRefresh()
        let work = Task { @MainActor in
            await PhoneModel.shared.backgroundRefresh()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }

    // MARK: Notifications

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // In the foreground the thread already shows it; keep it in Notification Center only.
        completionHandler([.list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let convo = info["conversation_id"] as? String {
            Task { @MainActor in Navigation.shared.open(conversation: convo) }
        }
        completionHandler()
    }
}

/// Simple shared navigation state so notifications and debug hooks can open a thread.
@MainActor
final class Navigation: ObservableObject {
    static let shared = Navigation()
    @Published var path: [Route] = []
    @Published var composing = false

    enum Route: Hashable {
        case conversation(String)
        case answer(String)
        case settings
    }

    func open(conversation: String) { path = [.conversation(conversation)] }
}
