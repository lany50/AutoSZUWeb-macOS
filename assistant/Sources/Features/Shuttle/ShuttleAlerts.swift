import Foundation
import UserNotifications

@MainActor
struct ShuttleAlerts {
    enum Failure: LocalizedError {
        case unavailable
        case notAuthorized

        var errorDescription: String? {
            switch self {
            case .unavailable: "当前环境无法发送小巴提醒。"
            case .notAuthorized: "请在「系统设置 → 通知」中允许深大助手发送通知。"
            }
        }
    }

    private static var canUseNotifications: Bool {
        !AppRuntime.isIsolated && Bundle.main.bundleIdentifier != nil
    }

    static func authorize() async -> Bool {
        guard canUseNotifications, !Task.isCancelled else { return false }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard !Task.isCancelled else { return false }
        switch settings.authorizationStatus {
        case .authorized:
            return true
        case .notDetermined:
            do { return try await center.requestAuthorization(options: [.alert, .sound]) }
            catch { return false }
        default:
            return false
        }
    }

    private static func identifier(_ id: String) -> String { "szu.shuttle." + id }

    /// Use the local watch ID for navigation. Do not attach location, account or session data.
    static func request(id: String, title: String, body: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["shuttleID": id]
        return UNNotificationRequest(identifier: identifier(id), content: content, trigger: nil)
    }

    /// A successful add means macOS accepted the request. Focus can still silence the banner.
    static func send(id: String, title: String, body: String) async throws {
        guard canUseNotifications else { throw Failure.unavailable }
        try Task.checkCancellation()
        let center = UNUserNotificationCenter.current()
        // Access may have been revoked since the watch was started. Never prompt in the background.
        guard await center.notificationSettings().authorizationStatus == .authorized else {
            throw Failure.notAuthorized
        }
        try Task.checkCancellation()
        try await center.add(request(id: id, title: title, body: body))
    }

    static func cancel(id: String) {
        guard canUseNotifications else { return }
        let center = UNUserNotificationCenter.current()
        let ids = [identifier(id)]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
}
