import Foundation
import CryptoKit
import Observation
import UserNotifications

struct FinderFavorite: Codable, Identifiable {
    let id: String
    let name: String
    let query: FinderQuery
    let daysAhead: Int
}

struct FinderWatch: Codable, Identifiable {
    let id: String
    let query: FinderQuery
    let remindAt: Date?
    var resources: Set<String> = []
    var lastChecked: Date?
    var failedChecks = 0
    var notified = false

    var notificationID: String { "szu.finder." + id }

    func due(at now: Date) -> Bool {
        guard remindAt == nil, !notified, !query.expired(at: now) else { return false }
        let interval = min(3600, 600 * (1 << min(max(0, failedChecks), 3)))
        return lastChecked.map { now.timeIntervalSince($0) >= Double(interval) } ?? true
    }

    mutating func remember(_ inventory: FinderInventory) {
        for cabin in inventory.library?.cabins ?? [] where query.matches(cabin) {
            resources.insert("lib-" + cabin.id)
            resources.insert("name-" + cabin.name)
        }
        for (room, _) in inventory.community where query.matches(room) {
            resources.insert("community-" + room.name)
        }
    }

    /// Confirmed adjacent half hours in one community room may be separate order rows.
    func fulfilled(by items: [MyReservationItem]) -> Bool {
        var intervals: [String: [LibraryTimeWindow]] = [:]
        for item in items where item.dateText == query.date && !item.isMockData &&
            (item.status == .active || item.status == .upcoming) {
            let key: String
            switch item.system {
            case .sports: continue
            case .library: key = item.bookingResourceID.map { "lib-" + $0 } ?? "name-" + item.title
            case .community: key = "community-" + item.title
            }
            guard resources.contains(key) else { continue }
            let pair = item.timeRange.split(separator: "-")
            guard pair.count == 2, let a = LibrarySlotBuilder.parseHHMM(String(pair[0])),
                  let b = LibrarySlotBuilder.parseHHMM(String(pair[1])) else { continue }
            let start = max(a, query.from), end = min(b == 0 ? 1440 : b, query.until)
            if start < end { intervals[key, default: []].append(.init(startMinutes: start, endMinutes: end)) }
        }
        return intervals.values.contains { spans in
            LibrarySlotBuilder.mergeIntervals(spans).contains { $0.endMinutes - $0.startMinutes >= query.minutes }
        }
    }
}

@MainActor @Observable
final class SpaceFinderStore {
    private let defaults: UserDefaults
    private static let accountKey = "finder.account.v1"
    private var account: String
    private var favoritesKey: String { "finder.favorites.v1." + account }
    private static let watchesKey = "finder.watches.v1"
    private(set) var favorites: [FinderFavorite] = []
    private(set) var watches: [FinderWatch] = []
    private(set) var rooms: [FinderRoom] = []
    private(set) var issues: [String] = []
    private(set) var checked: Date?
    private(set) var searching = false
    private(set) var requestID = 0
    private(set) var needsSearch = false
    var message: String?
    var query: FinderQuery {
        didSet {
            if query != oldValue {
                foreground?.cancel()
                generation += 1
                clearResults()
                message = nil
                searching = false
                needsSearch = false
            }
        }
    }
    @ObservationIgnored private var inventory = FinderInventory()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var foreground: Task<FinderInventory, Never>?
    @ObservationIgnored private var polling = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
        account = defaults.string(forKey: Self.accountKey) ?? "guest"
        let cal = CommunityScheduleClock.calendar
        let today = cal.startOfDay(for: Date())
        let campus = defaults.string(forKey: "settings.defaultCampus").flatMap(Campus.init(rawValue:)) ?? .yuehai
        let tomorrow = AppRuntime.isIsolated || cal.component(.hour, from: Date()) >= 21
        query = .init(day: today.addingTimeInterval(tomorrow ? 86400 : 0), campus: campus)
        if let data = defaults.data(forKey: favoritesKey),
           let saved = try? JSONDecoder().decode([FinderFavorite].self, from: data) { favorites = saved }
        if let data = defaults.data(forKey: Self.watchesKey),
           let saved = try? JSONDecoder().decode([FinderWatch].self, from: data) { watches = saved }
        if AppRuntime.isIsolated { needsSearch = true }
    }

    func alignAccount(_ auth: AuthenticationManager) {
        let saved = CommunityPortalLogin.owner(auth.readCredentials())
        let library = auth.readLibraryAccNo().map(String.init) ?? auth.readLibraryToken()
        let sports = auth.readSportsIdentity()?.userId
        let identity = [saved, library, sports].map { $0 ?? "" }.joined(separator: "|")
        let scope = identity == "||" ? "guest" : SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }.joined()
        guard scope != account else { return }
        for watch in watches { stop(watch.id) }
        account = scope
        defaults.set(scope, forKey: Self.accountKey)
        favorites = defaults.data(forKey: favoritesKey).flatMap { try? JSONDecoder().decode([FinderFavorite].self, from: $0) } ?? []
        foreground?.cancel()
        generation += 1
        searching = false
        needsSearch = false
        query = FinderQuery(day: query.day, campus: query.campus)
        clearResults()
        message = nil
    }

    private func clearResults() {
        inventory = FinderInventory()
        rooms = []
        issues = []
        checked = nil
    }

    private func request(_ value: FinderQuery) {
        query = value
        clearResults()
        requestID += 1
        needsSearch = true
    }

    func prepare(day: Date, from: Int, until: Int, room: String = "", campus: Campus? = nil) {
        let start = max(0, min(from, 1439)), end = min(until, 1440)
        let duration = max(15, room.isEmpty ? min(60, end - start) : end - start)
        var value = FinderQuery(day: CommunityScheduleClock.calendar.startOfDay(for: day),
                                from: start, until: end, minutes: duration, campus: campus ?? query.campus, room: room)
        if room.contains("丽湖") { value.campus = .lihu }
        else if room.contains("粤海") { value.campus = .yuehai }
        request(value)
    }

    func saveFavorite(_ name: String, now: Date = .now) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, query.valid else { return }
        let cal = CommunityScheduleClock.calendar
        let offset = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: query.day).day ?? 0
        favorites.append(.init(id: UUID().uuidString, name: title, query: query, daysAhead: max(0, offset)))
        defaults.set(try? JSONEncoder().encode(favorites), forKey: favoritesKey)
    }

    func deleteFavorite(_ id: String) {
        favorites.removeAll { $0.id == id }
        defaults.set(try? JSONEncoder().encode(favorites), forKey: favoritesKey)
    }

    func applyFavorite(_ id: String, now: Date = .now) {
        guard let favorite = favorites.first(where: { $0.id == id }) else { return }
        let cal = CommunityScheduleClock.calendar
        var next = favorite.query
        next.day = cal.date(byAdding: .day, value: favorite.daysAhead, to: cal.startOfDay(for: now)) ?? now
        request(next)
    }

    func openNotice(_ id: String) {
        guard let watch = watches.first(where: { $0.id == id }) else {
            message = "该提醒已结束。可以重新选择日期查询。"
            return
        }
        request(watch.query)
    }

    func search(manager: ReservationManager) async {
        alignAccount(manager.authManager)
        needsSearch = false
        let current = query
        guard current.valid, !current.expired(at: .now) else {
            clearResults()
            message = "请选一个仍有足够时间的范围。"
            return
        }
        foreground?.cancel()
        generation += 1
        let token = generation
        clearResults()
        message = nil
        searching = true
        let task = Task { await Self.fetch(current, manager: manager) }
        foreground = task
        let data = await task.value
        alignAccount(manager.authManager)
        guard token == generation else { return }
        foreground = nil
        searching = false
        inventory = data
        issues = data.issues
        checked = .now
        rooms = Self.available(data, for: current, manager: manager)
    }

    func refilter(manager: ReservationManager) {
        guard checked != nil else { return }
        rooms = Self.available(inventory, for: query, manager: manager)
    }

    private static func available(_ data: FinderInventory, for query: FinderQuery, manager: ReservationManager) -> [FinderRoom] {
        let minimum = manager.settings.requireFullDuration ? manager.settings.defaultBookingMinutes : 0
        let buffer = manager.agenda.buffer
        let entries = (manager.scheduledBookings + manager.agenda.courses + manager.agenda.companions.flatMap { $0 })
            .filter { $0.overlaps(query.at(query.from), query.at(query.until), buffer: buffer) }
        let boundaries = Set(entries.map { Int(ceil($0.end.timeIntervalSince(query.day) / 60)) + buffer })
        return data.results(for: query, now: .now, libraryMinimum: minimum, extraStarts: boundaries) { a, b in
            entries.contains { $0.overlaps(a, b, buffer: buffer) }
        }
    }

    private static func fetch(_ query: FinderQuery, manager: ReservationManager) async -> FinderInventory {
        async let community = fetchCommunity(query)
        var snapshot: LibraryScheduleSnapshot?
        var issue: String?
        if query.purpose.library {
            do {
                let data = AppRuntime.isIsolated && manager.isLibraryLive
                    ? try await MockLibraryProvider().fetchSchedule(campus: query.campus, date: query.day)
                    : try await manager.finderLibrary(campus: query.campus, date: query.day)
                if data.campus == query.campus && CommunityScheduleClock.iso(data.date) == query.date &&
                    (!data.isMockData || AppRuntime.isIsolated) { snapshot = data }
                else { issue = "图书馆返回的校区或日期不符，请刷新。" }
            } catch {
                issue = (error as? ProviderError)?.kind == .authExpired ? "请先在图书馆页登录。" : "图书馆余量暂时无法读取。"
            }
        }
        var data = await community
        data.library = snapshot
        if let issue { data.issues.insert(issue, at: 0) }
        return data
    }

    private nonisolated static func fetchCommunity(_ query: FinderQuery) async -> FinderInventory {
        var result = FinderInventory()
        guard query.purpose.community, query.minutes <= 120, query.party != .double, query.party != .quad else { return result }
        do {
            if AppRuntime.isIsolated {
                #if DEBUG
                for room in CommunitySpaceDemo.venues where query.matches(room) {
                    if let day = CommunitySpaceDemo.days(for: room).first(where: { $0.date == query.date }) {
                        result.community.append((room, day))
                    }
                }
                #endif
                return result
            }
            let rooms = try await CommunityVenueService.directory().filter(query.matches)
            try Task.checkCancellation()
            var unavailable = 0, outside = 0
            // Limit simultaneous anonymous timetable reads, including on a broad manual query.
            await withTaskGroup(of: (CommunityVenue, [CommunityVenueDay]?).self) { group in
                var pending = rooms.makeIterator()
                func enqueue() {
                    if !Task.isCancelled, let room = pending.next() {
                        group.addTask { (room, try? await CommunityVenueService.days(for: room)) }
                    }
                }
                enqueue()
                enqueue()
                for await (room, days) in group {
                    enqueue()
                    if let day = days?.first(where: { $0.date == query.date }) { result.community.append((room, day)) }
                    else if days == nil { unavailable += 1 }
                    else { outside += 1 }
                }
            }
            if unavailable > 0 { result.issues.append("有 \(unavailable) 间社区场地暂时无法读取。") }
            if outside > 0 { result.issues.append("有 \(outside) 间社区场地未提供这一天的时间表。") }
        } catch {
            result.issues.append("暂时读不到社区场地目录，请检查校园网。")
        }
        return result
    }

    private func saveWatches() { defaults.set(try? JSONEncoder().encode(watches), forKey: Self.watchesKey) }

    func subscribe(manager: ReservationManager, at reminder: Date? = nil) async {
        alignAccount(manager.authManager)
        let owner = account
        let current = query
        guard current.valid, !current.expired(at: .now) else { message = "查询时间已经过期。"; return }
        if let reminder, reminder <= .now || current.expired(at: reminder) {
            message = "提醒时间应早于最后可开始的时间。"
            return
        }
        guard !AppRuntime.isIsolated else { message = "演示模式不会查询后台余量或安排通知。"; return }
        guard await manager.notificationManager.requestAuthorizationIfNeeded() else {
            message = "请在系统设置中允许深大助手发送通知。"
            return
        }
        alignAccount(manager.authManager)
        guard query == current, owner == account else { return }
        guard !watches.contains(where: { $0.query == current && !$0.notified && $0.remindAt == reminder }) else {
            message = "相同条件已开启提醒。"
            return
        }
        var watch = FinderWatch(id: UUID().uuidString, query: current, remindAt: reminder)
        watch.remember(inventory)
        watches.append(watch)
        saveWatches()
        if let reminder {
            do { try await Self.notify(watch, room: nil, on: reminder) }
            catch { stop(watch.id); message = "未能安排提醒，请检查系统通知权限。"; return }
            if !watches.contains(where: { $0.id == watch.id }) { removeNotifications(watch) }
            else { message = "到时会提醒你回来查询。" }
        } else {
            message = "有符合条件的空位时提醒一次。"
            await tick(manager: manager)
        }
    }

    private static func notify(_ watch: FinderWatch, room: FinderRoom?, on date: Date? = nil) async throws {
        guard !AppRuntime.isIsolated else { return }
        let content = UNMutableNotificationContent()
        content.title = room == nil ? "该查空位了" : "发现符合条件的空位"
        if let room, let window = room.choices.first {
            content.body = "\(watch.query.date) \(window.label) · \(room.name)。点开重新核对余量。"
        } else { content.body = watch.query.date + " · " + watch.query.summary }
        content.sound = .default
        content.userInfo = ["finderID": watch.id]
        let trigger: UNCalendarNotificationTrigger? = date.map {
            let comps = CommunityScheduleClock.calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .timeZone], from: $0)
            return UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        }
        try await UNUserNotificationCenter.current().add(.init(identifier: watch.notificationID, content: content, trigger: trigger))
    }

    private func removeNotifications(_ watch: FinderWatch) {
        guard !AppRuntime.isIsolated else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [watch.notificationID])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [watch.notificationID])
    }

    func stop(_ id: String) {
        guard let watch = watches.first(where: { $0.id == id }) else { return }
        watches.removeAll { $0.id == id }
        saveWatches()
        removeNotifications(watch)
    }

    func reconcileReservations(items: [MyReservationItem]) {
        for watch in watches where watch.fulfilled(by: items) { stop(watch.id) }
    }

    func expire(at now: Date) {
        for watch in watches where watch.query.expired(at: now) { stop(watch.id) }
        let today = CommunityScheduleClock.calendar.startOfDay(for: now)
        if query.day < today {
            query.day = today
            message = "原查询日期已过，已切换到今天。"
        }
    }

    func tick(manager: ReservationManager) async {
        guard !AppRuntime.isIsolated, !polling, !watches.isEmpty else { return }
        alignAccount(manager.authManager)
        expire(at: .now)
        guard manager.settings.backgroundMode == .full, manager.networkMonitor.isConnected else { return }
        polling = true
        defer { polling = false }
        // Reuse a single day's broad scan for overlapping subscriptions.
        var scans = [FinderQuery: FinderInventory]()
        for watch in watches where watch.due(at: .now) {
            guard manager.settings.backgroundMode == .full, !Task.isCancelled else { return }
            guard let i = watches.firstIndex(where: { $0.id == watch.id }) else { continue }
            watches[i].lastChecked = .now
            saveWatches()
            var key = watch.query
            key.from = 0
            key.until = 1440
            let data: FinderInventory
            if let previous = scans[key] { data = previous }
            else if query == watch.query, let checked, Date().timeIntervalSince(checked) < 30 { data = inventory }
            else { data = await Self.fetch(watch.query, manager: manager) }
            alignAccount(manager.authManager)
            scans[key] = data
            guard manager.settings.backgroundMode == .full, !Task.isCancelled else { return }
            guard let index = watches.firstIndex(where: { $0.id == watch.id }) else { continue }
            watches[index].remember(data)
            watches[index].failedChecks = data.issues.isEmpty ? 0 : min(3, watch.failedChecks + 1)
            saveWatches()
            guard let first = Self.available(data, for: watch.query, manager: manager).first else { continue }
            do {
                try await Self.notify(watch, room: first)
                if let active = watches.firstIndex(where: { $0.id == watch.id }) {
                    watches[active].notified = true
                    saveWatches()
                } else { removeNotifications(watch) }
            } catch { message = "未能发送空位通知，请检查系统通知权限。" }
        }
    }
}
