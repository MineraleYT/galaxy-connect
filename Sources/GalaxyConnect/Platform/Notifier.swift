import UserNotifications

/// Local notifications (nothing leaves the Mac). Only posted for switches the user turned on.
enum Notifier {
    /// What the person did with an incoming call notification.
    enum CallAction { case accept, decline, open }

    /// Called with the call's ID when an incoming call notification is clicked or one of its buttons is.
    @MainActor static var onCallAction: ((String, CallAction) -> Void)?

    /// Called with the number when the notification for a text is clicked.
    @MainActor static var onTextOpened: ((String) -> Void)?

    private static let textPartyKey = "textParty"
    private static let textThread = "texts"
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

    /// The notification for a text that arrived; a click on it opens the conversation with `party`.
    static func postText(id: String, party: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = textThread
        content.userInfo = [textPartyKey: party]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "text-\(id)", content: content, trigger: nil))
    }

    /// Takes away every notification for a text: texts were turned off, or the account signed out.
    static func removeTexts() {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            let ids = delivered.map(\.request).filter { $0.content.threadIdentifier == textThread }.map(\.identifier)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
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
            if let party = content.userInfo[Notifier.textPartyKey] as? String {
                guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { Notifier.onTextOpened?(party) }
                }
                return
            }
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
