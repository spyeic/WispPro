import Foundation
import UserNotifications

/// The single notification per answer. Only the phone posts it; iOS mirrors it to the watch
/// when the phone is locked. Identifier = task_id, so even a racing duplicate replaces itself.
enum Notifier {
    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func notifyIfNeeded(_ task: WispTask, isMine: Bool, guard notifyGuard: NotifyGuard) {
        guard !DemoMode.isOn,
              NotificationPolicy.shouldNotify(task, isMine: isMine),
              let text = NotificationPolicy.content(for: task),
              notifyGuard.claim(task.taskId) else { return }
        let content = UNMutableNotificationContent()
        content.title = text.title
        if !text.body.isEmpty { content.body = text.body }
        content.sound = .default
        content.threadIdentifier = task.conversationId
        content.userInfo = ["task_id": task.taskId, "conversation_id": task.conversationId]
        let request = UNNotificationRequest(identifier: task.taskId, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}
