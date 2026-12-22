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
    /// Told about a Copy Code from a notification, so the Fill panel can go.
    @MainActor var onCopy: ((String) -> Void)?

    static let codeCategory = "signInCode"
    static let linkCategory = "signInLink"
    static let copyAction = "copy"

    func install() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // No .foreground option, so copying leaves Letterbox in the background.
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.codeCategory, actions: [UNNotificationAction(identifier: Self.copyAction, title: "Copy Code")], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.linkCategory, actions: [UNNotificationAction(identifier: Self.copyAction, title: "Copy Link")], intentIdentifiers: []),
        ])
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
                var info: [String: String] = [:]
                if let id = notification.conversationID { info["conversation"] = id }
                if let signIn = notification.signIn {
                    info["copy"] = signIn.copyText
                    content.categoryIdentifier = signIn.isCode ? Self.codeCategory : Self.linkCategory
                }
                content.userInfo = info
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
        if response.actionIdentifier == Self.copyAction, let value = response.notification.request.content.userInfo["copy"] as? String {
            await MainActor.run {
                Pasteboard.copySecret(value)
                onCopy?(value)
            }
            return
        }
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
