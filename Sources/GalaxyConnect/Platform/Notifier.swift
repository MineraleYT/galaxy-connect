import UserNotifications

/// Local notifications (nothing leaves the Mac). Only posted for switches the user turned on.
enum Notifier {
    /// What the person did with an incoming call notification.
    enum CallAction { case accept, decline, open }

    /// Called with the call's ID when an incoming call notification is clicked or one of its buttons is.
    @MainActor static var onCallAction: ((String, CallAction) -> Void)?

    private static let callCategory = "incoming-call"
    private static let callIDKey = "callID"
    private static let acceptAction = "accept"
    private static let declineAction = "decline"

    /// At launch: registers the incoming call buttons and handles clicks on them.
    @MainActor static func setUp() {
        let center = UNUserNotificationCenter.current()
        center.delegate = Delegate.shared
        let accept = UNNotificationAction(identifier: acceptAction, title: String(localized: "Accetta"), options: [.foreground])
        let decline = UNNotificationAction(identifier: declineAction, title: String(localized: "Rifiuta"), options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: callCategory, actions: [decline, accept], intentIdentifiers: [], options: []),
        ])
    }

    /// Asks macOS once (later calls answer at once). `then` runs on the main thread, with the answer.
    static func requestPermission(then: (@MainActor (Bool) -> Void)? = nil) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard let then else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { then(granted) } }
        }
    }

    /// Whether notifications can show up at all (allowed in System Settings).
    static func canAlert() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return [.authorized, .provisional].contains(settings.authorizationStatus) && settings.alertSetting == .enabled
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// The notification for a call ringing on this Mac, with Accept and Decline. Silent: the app rings itself.
    static func postIncomingCall(id: String, name: String, number: String) {
        let content = UNMutableNotificationContent()
        content.title = !name.isEmpty ? name : (!number.isEmpty ? number : String(localized: "Numero sconosciuto"))
        if !name.isEmpty, !number.isEmpty { content.subtitle = number }
        content.body = String(localized: "Chiamata in arrivo")
        content.categoryIdentifier = callCategory
        content.userInfo = [callIDKey: id]
        content.interruptionLevel = .active
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: callIdentifier(id), content: content, trigger: nil))
    }

    /// Takes the incoming call notification away: the call stopped ringing here.
    static func removeIncomingCall(id: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [callIdentifier(id)])
        center.removeDeliveredNotifications(withIdentifiers: [callIdentifier(id)])
    }

    private static func callIdentifier(_ id: String) -> String { "incoming-call-\(id)" }

    private final class Delegate: NSObject, UNUserNotificationCenterDelegate {
        static let shared = Delegate()

        /// While the app is in front, only incoming calls show up (other notifications stay quiet, as before).
        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            completionHandler(notification.request.content.categoryIdentifier == Notifier.callCategory ? [.banner, .list] : [])
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                    withCompletionHandler completionHandler: @escaping () -> Void) {
            defer { completionHandler() }
            let content = response.notification.request.content
            guard content.categoryIdentifier == Notifier.callCategory, let id = content.userInfo[Notifier.callIDKey] as? String else { return }
            let action: CallAction
            switch response.actionIdentifier {
            case Notifier.acceptAction: action = .accept
            case Notifier.declineAction: action = .decline
            case UNNotificationDefaultActionIdentifier: action = .open
            default: return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { Notifier.onCallAction?(id, action) }
            }
        }
    }
}
