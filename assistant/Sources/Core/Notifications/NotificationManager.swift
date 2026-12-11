import Foundation
import Observation
import UserNotifications

/// Schedules local macOS reminders 15 minutes before confirmed upcoming reservations.
@MainActor
@Observable
public final class NotificationManager {
    public private(set) var authorizationGranted: Bool = false

    private static let reminderPrefix = "szu.reservation.reminder."

    private var mutedIDs: Set<String>
    private let defaults: UserDefaults?
    private var revision = 0
    /// Optional observation point for an isolated host; production does not retain sync inputs.
    struct SyncInput {
        let items: [MyReservationItem]
        let owners: [ReservationSystemKind: String]
        let authoritative: Set<ReservationSystemKind>
        let muted: Set<String>
        let enabled: Bool
    }
    @ObservationIgnored var observeSync: ((SyncInput) -> Void)?

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? (AppRuntime.isIsolated ? nil : .standard)
        mutedIDs = Set(self.defaults?.stringArray(forKey: "reminders.muted") ?? [])
    }

    static func scope(_ source: ReservationSystemKind, _ owner: String) -> String {
        "\(reminderPrefix)v2.\(source.storageName).\(owner)."
    }

    func isMuted(_ item: MyReservationItem, owner: String) -> Bool {
        mutedIDs.contains(Self.scope(item.system, owner) + item.id)
    }

    func setMuted(_ muted: Bool, for item: MyReservationItem, owner: String) {
        let key = Self.scope(item.system, owner) + item.id
        if muted { mutedIDs.insert(key) } else { mutedIDs.remove(key) }
        defaults?.set(Array(mutedIDs), forKey: "reminders.muted")
    }

    /// IDs owned by a failed source and current account remain scheduled.
    /// Pre-v2 IDs cannot be assigned to one source, so migrate them only after both sources answer.
    static func obsoleteIDs(existing: [String], owners: [ReservationSystemKind: String],
                            authoritative: Set<ReservationSystemKind>, desired: Set<String>, enabled: Bool,
                            muted: Set<String> = []) -> [String] {
        existing.filter { id in
            guard id.hasPrefix(reminderPrefix) else { return false }
            guard enabled else { return true }
            // An explicit per-order opt-out can cancel its own ID even while its school source is offline.
            if muted.contains(id) { return true }
            for source in ReservationSystemKind.allCases where id.hasPrefix("\(reminderPrefix)v2.\(source.storageName).") {
                guard let owner = owners[source], id.hasPrefix(scope(source, owner)) else { return true }
                return authoritative.contains(source) && !desired.contains(id)
            }
            return authoritative.isSuperset(of: [.library, .sports])
        }
    }

    func removeCommunityReminders(owner: String) async {
        guard !AppRuntime.isIsolated, Bundle.main.bundleIdentifier != nil else { return }
        revision += 1
        let center = UNUserNotificationCenter.current()
        let prefix = Self.scope(.community, owner)
        let ids = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    public func requestAuthorizationIfNeeded() async -> Bool {
        guard Bundle.main.bundleIdentifier != nil,
              !AppRuntime.isIsolated else {
            return false
        }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .authorized {
            authorizationGranted = true
            return true
        }
        if settings.authorizationStatus == .notDetermined {
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            authorizationGranted = granted
            return granted
        }
        authorizationGranted = false
        return false
    }

    func syncReminders(for items: [MyReservationItem], owners: [ReservationSystemKind: String],
                       authoritative: Set<ReservationSystemKind>, enabled: Bool, leadMinutes: Int = 15) async {
        observeSync?(.init(items: items, owners: owners, authoritative: authoritative, muted: mutedIDs, enabled: enabled))
        guard !AppRuntime.isIsolated, Bundle.main.bundleIdentifier != nil else { return }
        revision += 1
        let thisRevision = revision
        let center = UNUserNotificationCenter.current()
        let now = Date()
        var requests: [String: UNNotificationRequest] = [:]
        for item in items where enabled && !item.isMockData && item.status == .upcoming {
            guard let owner = owners[item.system], authoritative.contains(item.system),
                  !isMuted(item, owner: owner), let startDate = item.startDate else { continue }
            let fire = startDate.addingTimeInterval(TimeInterval(-leadMinutes * 60))
            guard fire > now else { continue }
            let content = UNMutableNotificationContent()
            content.title = "预约即将开始 · \(item.system.rawValue)"
            content.body = "\(item.title)（\(item.location)）将在 \(item.timeRange) 开始"
            content.sound = .default
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            let id = Self.scope(item.system, owner) + item.id
            requests[id] = UNNotificationRequest(identifier: id, content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false))
        }
        let pending = await center.pendingNotificationRequests()
        guard thisRevision == revision else { return }
        let obsolete = Self.obsoleteIDs(existing: pending.map(\.identifier), owners: owners,
            authoritative: authoritative, desired: Set(requests.keys), enabled: enabled, muted: mutedIDs)
        if !obsolete.isEmpty { center.removePendingNotificationRequests(withIdentifiers: obsolete) }
        guard !requests.isEmpty, await requestAuthorizationIfNeeded(), thisRevision == revision else { return }
        for request in requests.values {
            guard thisRevision == revision else { return }
            try? await center.add(request)
        }
    }

    public func sendTestNotification() async -> Bool {
        let allowed = await requestAuthorizationIfNeeded()
        guard allowed else { return false }

        let content = UNMutableNotificationContent()
        content.title = "深大预约助手"
        content.body = "通知已开启，将在预约开始前 15 分钟提醒你。"
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(
            identifier: "szu.reservation.test.\(UUID().uuidString)",
            content: content,
            trigger: trigger
        )
        do { try await UNUserNotificationCenter.current().add(request); return true } catch { return false }
    }

    nonisolated public static func parseStartDate(
        dateText: String,
        timeRange: String,
        timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    ) -> Date? {
        let startPart = timeRange.split(separator: "-").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !dateText.isEmpty, !startPart.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: "\(dateText) \(startPart)")
    }
}
