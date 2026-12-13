import Foundation
import Observation
import UserNotifications

/// Only confirmed, account-scoped school records can create notifications.
@MainActor
@Observable
public final class NotificationManager {
    public private(set) var authorizationGranted: Bool = false
    private(set) var issueMessage: String?

    private static let reminderPrefix = "szu.reservation.reminder."
    private static let endPrefix = reminderPrefix + "end."
    private static let arrivalKey = "reminders.arrivals"
    private static let denied = "系统通知未开启。请在「系统设置 → 通知」中允许深大助手发送通知。"
    private static let failure = "部分提醒未能安排，请检查通知权限后刷新预约。"

    private var mutedIDs: Set<String>
    private let defaults: UserDefaults?
    private var revision = 0
    private var scheduled: [String: Date] = [:]
    private var failed: Set<String> = []
    private var currentOwners: [ReservationSystemKind: String] = [:]
    private var arrivals: [String: Arrival] = [:]

    /// Store the trigger time, not a claim that macOS actually showed a banner.
    struct Arrival: Codable, Equatable {
        let start: Date
        let fire: Date
    }

    struct Reminder: Equatable {
        let id: String
        let owner: String
        let item: MyReservationItem
        let fire: Date
        let isEnd: Bool

        var request: UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.title = (isEnd ? "预约即将结束" : "预约即将开始") + " · " + item.system.rawValue
            content.body = [item.title, item.location, item.timeRange].filter { !$0.isEmpty }.joined(separator: " · ")
            content.sound = .default
            content.userInfo = ["rowID": item.rowID, "owner": owner]
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
            let parts = calendar.dateComponents([.timeZone, .year, .month, .day, .hour, .minute, .second], from: fire)
            return UNNotificationRequest(identifier: id, content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
        }
    }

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
        if let data = self.defaults?.data(forKey: Self.arrivalKey),
           let saved = try? JSONDecoder().decode([String: Arrival].self, from: data) {
            arrivals = saved
        }
    }

    static func scope(_ source: ReservationSystemKind, _ owner: String) -> String {
        "\(reminderPrefix)v2.\(source.storageName).\(owner)."
    }

    static func endID(for id: String) -> String {
        endPrefix + id.dropFirst(reminderPrefix.count)
    }

    private static func baseID(_ id: String) -> String {
        id.hasPrefix(endPrefix) ? reminderPrefix + id.dropFirst(endPrefix.count) : id
    }

    func isMuted(_ item: MyReservationItem, owner: String) -> Bool {
        mutedIDs.contains(Self.scope(item.system, owner) + item.id)
    }

    func setMuted(_ muted: Bool, for item: MyReservationItem, owner: String) {
        let key = Self.scope(item.system, owner) + item.id
        if muted { mutedIDs.insert(key) } else { mutedIDs.remove(key) }
        defaults?.set(Array(mutedIDs), forKey: "reminders.muted")
    }

    /// IDs owned by a failed source and current account remain scheduled unless explicitly muted.
    static func obsoleteIDs(existing: [String], owners: [ReservationSystemKind: String],
                            authoritative: Set<ReservationSystemKind>, desired: Set<String>, enabled: Bool,
                            muted: Set<String> = [], endReminderEnabled: Bool = true) -> [String] {
        existing.filter { id in
            guard id.hasPrefix(reminderPrefix) else { return false }
            let base = baseID(id)
            if !enabled || muted.contains(base) || (!endReminderEnabled && base != id) { return true }
            for source in ReservationSystemKind.allCases where base.hasPrefix("\(reminderPrefix)v2.\(source.storageName).") {
                guard let owner = owners[source], base.hasPrefix(scope(source, owner)) else { return true }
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
        let ids = await center.pendingNotificationRequests().map(\.identifier).filter { Self.baseID($0).hasPrefix(prefix) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        for id in ids { scheduled[id] = nil }
    }

    public func requestAuthorizationIfNeeded() async -> Bool {
        guard Bundle.main.bundleIdentifier != nil, !AppRuntime.isIsolated else { return false }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            authorizationGranted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        } else {
            authorizationGranted = settings.authorizationStatus == .authorized
        }
        if !authorizationGranted { issueMessage = Self.denied }
        else if issueMessage == Self.denied { issueMessage = nil }
        return authorizationGranted
    }

    /// A first sync inside the lead window gets one prompt reminder. A refresh after the
    /// original trigger, including after relaunch, must not generate a second alert.
    static func reminders(for item: MyReservationItem, owner: String, now: Date, leadMinutes: Int,
                          endReminderEnabled: Bool, previous: Arrival?) -> [Reminder] {
        guard !item.isMockData, [.active, .upcoming].contains(item.status), let start = item.startDate else { return [] }
        let id = scope(item.system, owner) + item.id
        var result: [Reminder] = []
        let earlier = previous?.start == start ? previous?.fire : nil
        if item.status == .upcoming, start > now, earlier.map({ $0 > now }) ?? true {
            let lead = [5, 15, 30].contains(leadMinutes) ? leadMinutes : 15
            let ideal = start.addingTimeInterval(-Double(lead * 60))
            // Round up so a same-second calendar trigger cannot accidentally be in the past.
            let soon = Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970) + 2)
            let fire = ideal > now ? ideal : min(earlier ?? soon, soon)
            if fire < start {
                result.append(.init(id: id, owner: owner, item: item, fire: fire, isEnd: false))
            }
        }
        if endReminderEnabled, let end = item.endDate {
            let fire = end.addingTimeInterval(-600)
            if fire > now && fire > start {
                result.append(.init(id: endID(for: id), owner: owner, item: item, fire: fire, isEnd: true))
            }
        }
        return result
    }

    /// Only requests acknowledged by the notification center count as scheduled.
    func reminderSummary(for item: MyReservationItem, at now: Date) -> (text: String, scheduled: Bool) {
        guard let owner = currentOwners[item.system] else { return ("提醒待核对", false) }
        let id = Self.scope(item.system, owner) + item.id
        let endID = Self.endID(for: id)
        if issueMessage == Self.denied { return ("系统通知未开启", false) }
        var labels: [String] = []
        for (key, label) in [(id, "到场"), (endID, "结束前")] {
            if let fire = scheduled[key], fire > now {
                labels.append("\(label)提醒 \(CommunityScheduleClock.time(fire))")
            }
        }
        let installed = !labels.isEmpty
        if failed.contains(id) || failed.contains(endID) { labels.append("提醒安排失败") }
        if !labels.isEmpty { return (labels.joined(separator: " · "), installed) }
        if let previous = arrivals[id], previous.start == item.startDate, previous.fire <= now {
            return ("已过到场提醒时间", false)
        }
        return ("未安排提醒", false)
    }

    func syncReminders(for items: [MyReservationItem], owners: [ReservationSystemKind: String],
                       authoritative: Set<ReservationSystemKind>, enabled: Bool, leadMinutes: Int = 15,
                       endReminderEnabled: Bool = false) async {
        observeSync?(.init(items: items, owners: owners, authoritative: authoritative, muted: mutedIDs, enabled: enabled))
        guard !AppRuntime.isIsolated, Bundle.main.bundleIdentifier != nil else { return }
        revision += 1
        let thisRevision = revision
        let center = UNUserNotificationCenter.current()
        currentOwners = owners
        failed.removeAll()
        issueMessage = nil
        if enabled {
            let settings = await center.notificationSettings()
            guard thisRevision == revision else { return }
            authorizationGranted = settings.authorizationStatus == .authorized
            if settings.authorizationStatus == .denied { issueMessage = Self.denied }
            if settings.authorizationStatus == .notDetermined, items.contains(where: { item in
                guard let owner = owners[item.system], authoritative.contains(item.system),
                      !isMuted(item, owner: owner) else { return false }
                return !Self.reminders(for: item, owner: owner, now: Date(), leadMinutes: leadMinutes,
                    endReminderEnabled: endReminderEnabled, previous: nil).isEmpty
            }) {
                // The system prompt can outlive the lead window. Compute fire times only after the user replies.
                _ = await requestAuthorizationIfNeeded()
            }
        }
        let pending = await center.pendingNotificationRequests()
        guard thisRevision == revision else { return }
        let now = Date()
        let old = arrivals
        arrivals = arrivals.filter { id, value in
            value.start > now && owners.contains { id.hasPrefix(Self.scope($0.key, $0.value)) }
        }
        var desired: [String: Reminder] = [:]
        for item in items where enabled {
            guard let owner = owners[item.system], authoritative.contains(item.system),
                  !isMuted(item, owner: owner) else { continue }
            let previous = arrivals[Self.scope(item.system, owner) + item.id]
            for reminder in Self.reminders(for: item, owner: owner, now: now, leadMinutes: leadMinutes,
                                           endReminderEnabled: endReminderEnabled, previous: previous) {
                desired[reminder.id] = reminder
            }
        }
        let obsolete = Self.obsoleteIDs(existing: pending.map(\.identifier), owners: owners,
            authoritative: authoritative, desired: Set(desired.keys), enabled: enabled,
            muted: mutedIDs, endReminderEnabled: endReminderEnabled)
        if !obsolete.isEmpty { center.removePendingNotificationRequests(withIdentifiers: obsolete) }
        for id in obsolete where (arrivals[id]?.fire ?? .distantPast) > now { arrivals[id] = nil }
        if enabled && authorizationGranted {
            let existing = Dictionary(uniqueKeysWithValues: pending.map { ($0.identifier, $0) })
            for reminder in desired.values.sorted(by: { $0.fire < $1.fire }) {
                guard thisRevision == revision else { return }
                let request = reminder.request
                if let prior = existing[reminder.id], prior.content.isEqual(request.content),
                   prior.trigger?.isEqual(request.trigger) == true { continue }
                guard reminder.fire > Date() else { continue }
                do { try await center.add(request) }
                catch {
                    guard thisRevision == revision else { return }
                    failed.insert(reminder.id)
                }
            }
        }
        let actual = await center.pendingNotificationRequests()
        guard thisRevision == revision else { return }
        var installed: [String: Date] = [:]
        for request in actual where request.identifier.hasPrefix(Self.reminderPrefix) {
            if let trigger = request.trigger as? UNCalendarNotificationTrigger, let date = trigger.nextTriggerDate() {
                installed[request.identifier] = date
            }
        }
        scheduled = installed
        if enabled && authorizationGranted {
            for (id, reminder) in desired {
                if installed[id] != reminder.fire && reminder.fire > Date() { failed.insert(id) }
                if !failed.contains(id), !reminder.isEnd, let start = reminder.item.startDate {
                    arrivals[id] = Arrival(start: start, fire: reminder.fire)
                }
            }
        }
        if !failed.isEmpty { issueMessage = Self.failure }
        if arrivals != old { defaults?.set(try? JSONEncoder().encode(arrivals), forKey: Self.arrivalKey) }
    }

    public func sendTestNotification(leadMinutes: Int = 15) async -> Bool {
        let allowed = await requestAuthorizationIfNeeded()
        guard allowed else { return false }
        let content = UNMutableNotificationContent()
        content.title = "深大助手"
        content.body = "通知已开启，到场提醒设为提前 \(leadMinutes) 分钟。"
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: "szu.reservation.test.\(UUID().uuidString)",
                                            content: content, trigger: trigger)
        do { try await UNUserNotificationCenter.current().add(request); return true }
        catch { issueMessage = "测试通知未能安排，请稍后重试。"; return false }
    }

    nonisolated public static func parseStartDate(
        dateText: String,
        timeRange: String,
        timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    ) -> Date? {
        // This runs for each history row, list refresh and schedule check. Avoid allocating
        // date formatters for every historical record, and reject normalized invalid dates.
        let day = dateText.split(separator: "-", omittingEmptySubsequences: false)
        guard day.count == 3, day[0].count == 4, let year = Int(day[0]), let month = Int(day[1]),
              let date = Int(day[2]), let start = timeRange.split(separator: "-", omittingEmptySubsequences: false).first else {
            return nil
        }
        let clock = start.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard clock.count == 2 || clock.count == 3, let hour = Int(clock[0]), let minute = Int(clock[1]),
              let second = clock.count == 3 ? Int(clock[2]) : 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = DateComponents(year: year, month: month, day: date, hour: hour, minute: minute, second: second)
        return parts.isValidDate(in: calendar) ? calendar.date(from: parts) : nil
    }
}
