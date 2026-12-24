import AppKit
import ShisaAppKit
import ShisaClient
import ShisaCore
import UserNotifications

/// The notifications of macOS under the name and icon of the app.
@MainActor
final class SystemNotices: NSObject, NoticePoster {
    private nonisolated static let actionID = "open"
    private let center = UNUserNotificationCenter.current()
    private let clicked: @MainActor (OpenTarget) -> Void

    init(clicked: @escaping @MainActor (OpenTarget) -> Void) {
        self.clicked = clicked
        super.init()
        center.delegate = self
        center.setNotificationCategories(Set(Event.Kind.allCases.compactMap { kind in
            Notice.actionTitle(kind).map { title in
                let action = UNNotificationAction(identifier: Self.actionID, title: title, options: [.foreground])
                return UNNotificationCategory(identifier: kind.rawValue, actions: [action], intentIdentifiers: [])
            }
        }))
    }

    func permission() async -> NotificationPermission {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .authorized: return settings.alertSetting == .enabled && settings.alertStyle != .none ? .allowed : .hidden
        default: return .refused
        }
    }

    func ask() async -> NotificationPermission {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        return await permission()
    }

    func post(_ notice: Notice) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.categoryIdentifier = notice.kind.rawValue
        content.sound = notice.playsSound ? .default : nil
        content.userInfo = notice.action?.target.fields ?? [:]
        do {
            try await center.add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
            return true
        } catch {
            return false
        }
    }
}

extension SystemNotices: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard [Self.actionID, UNNotificationDefaultActionIdentifier].contains(response.actionIdentifier),
              let fields = response.notification.request.content.userInfo as? [String: String], let target = OpenTarget(fields: fields), target != .wake
        else { return }
        await clicked(target)
    }
}
