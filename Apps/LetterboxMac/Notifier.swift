import AppKit
import LetterboxCore
import UserNotifications

/// Posts new-mail alerts and routes clicks back to the window; the delegate is set at launch so a click that launches the app is seen.
final class Notifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = Notifier()

    private let lock = NSLock()
    private var opener: (@MainActor (String?) -> Void)?
    private var pendingOpen: String??
    private var authorization: Task<Bool, Never>?

    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    @MainActor
    func setOpener(_ opener: @escaping @MainActor (String?) -> Void) {
        let pending = lock.withLock {
            self.opener = opener
            defer { pendingOpen = nil }
            return pendingOpen
        }
        if let pending { opener(pending) }
    }

    @MainActor
    func post(_ notifications: [MailNotification]) {
        Task {
            guard await authorized() else { return }
            for notification in notifications {
                let content = UNMutableNotificationContent()
                content.title = notification.title
                content.subtitle = notification.subtitle
                content.body = notification.body
                content.sound = .default
                if let accountID = notification.accountID { content.threadIdentifier = accountID }
                if let id = notification.conversationID { content.userInfo = ["conversation": id] }
                let request = UNNotificationRequest(identifier: notification.id, content: content, trigger: nil)
                do {
                    try await UNUserNotificationCenter.current().add(request)
                } catch {
                    Log.ui.error("Couldn't post a notification: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// macOS shows the Dock badge only once notifications (with badges) are allowed, so this runs at launch.
    @MainActor
    func requestAuthorization() {
        Task { _ = await authorized() }
    }

    private func authorized() async -> Bool {
        let task = lock.withLock {
            if let authorization { return authorization }
            let task = Task<Bool, Never> {
                do {
                    return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                } catch {
                    Log.ui.error("Notification permission failed: \(error.localizedDescription, privacy: .public)")
                    return false
                }
            }
            authorization = task
            return task
        }
        return await task.value
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let conversation = response.notification.request.content.userInfo["conversation"] as? String
        await MainActor.run {
            NSApp.activate()
            NSApp.windows.first { $0.isVisible || $0.isMiniaturized }?.makeKeyAndOrderFront(nil)
            let opener = lock.withLock {
                if opener == nil { pendingOpen = .some(conversation) }
                return opener
            }
            opener?(conversation)
        }
    }
}
