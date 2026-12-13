import AppKit
import CryptoKit
import EventKit
import Observation

struct SportsFavorite: Identifiable, Codable, Equatable {
    let campus: Campus
    let sport: String
    let mode: SportsBookingMode
    let time: String?
    let venue: String
    var id: String { [campus.rawValue, sport, mode.rawValue, time ?? "", venue].joined(separator: "|") }
    var name: String { [sport, mode.displayName, time ?? "任意时段", venue == "全部" ? campus.displayName : venue].joined(separator: " · ") }
}

@MainActor @Observable
final class BookingShortcuts {
    private let defaults: UserDefaults
    private(set) var sports: [SportsFavorite]
    private var owner: String?
    private var key: String { "sports.savedSearches." + (owner ?? "guest") }
    init(defaults: UserDefaults) {
        self.defaults = defaults
        sports = []
        load()
    }
    func switchAccount(_ next: String?) {
        guard next != owner else { return }
        owner = next
        load()
    }
    private func load() {
        sports = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([SportsFavorite].self, from: $0) } ?? []
    }

    func toggle(_ value: SportsFavorite) {
        if sports.contains(value) { sports.removeAll { $0 == value } }
        else { sports.insert(value, at: 0) }
        defaults.set(try? JSONEncoder().encode(sports), forKey: key)
    }

    private var saving = Set<String>()

    func add(_ entry: AgendaEntry, for key: String, valid: @MainActor () -> Bool) async -> String {
        let key = "agenda.export." + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        guard !defaults.bool(forKey: key) else { return "已添加过这个预约，请在日历查看" }
        guard saving.insert(key).inserted else { return "正在添加这个预约" }
        defer { saving.remove(key) }
        let store = EKEventStore()
        do {
            guard try await store.requestWriteOnlyAccessToEvents(), let calendar = store.defaultCalendarForNewEvents else {
                return "请在系统设置中允许深大助手添加日历事件"
            }
            guard valid() else { return "预约状态已变化，请重新核对" }
            let event = EKEvent(eventStore: store)
            event.title = entry.title
            event.location = entry.location
            event.timeZone = CommunityScheduleClock.calendar.timeZone
            event.startDate = entry.start
            event.endDate = entry.end
            event.calendar = calendar
            event.notes = "来自深大助手。若学校订单有变，请手动更新此日历事件。"
            event.addAlarm(EKAlarm(relativeOffset: -900))
            try store.save(event, span: .thisEvent)
            defaults.set(true, forKey: key)
            return "已添加到日历，订单变更后请手动更新"
        } catch { return "日历添加失败，请检查日历权限和默认日历" }
    }
}

extension ReservationManager {
    var sportsFavorite: SportsFavorite {
        .init(campus: selectedSportsCampus, sport: selectedSportType, mode: selectedSportsBookingMode,
              time: selectedSportsTimeRange, venue: selectedVenueName)
    }

    func scheduleConflict(start: Date, end: Date) -> String? {
        guard start < end else { return nil }
        for entries in [agenda.courses, scheduledBookings] {
            if let entry = entries.first(where: { $0.overlaps(start, end, buffer: agenda.buffer) }) {
                return (entry.overlaps(start, end) ? "时间重叠" : "预留路程不足") + " · \(entry.times) \(entry.title)"
            }
        }
        if agenda.companions.contains(where: { $0.contains { $0.overlaps(start, end, buffer: agenda.buffer) } }) {
            return "同行人的日程有冲突"
        }
        return nil
    }

    func conflict(day: Date, start: String, end: String) -> String? {
        guard let a = LibrarySlotBuilder.parseHHMM(start), let b = LibrarySlotBuilder.parseHHMM(end),
              a < b else { return "请核对时段" }
        let base = CommunityScheduleClock.calendar.startOfDay(for: day)
        return scheduleConflict(start: base.addingTimeInterval(Double(a * 60)), end: base.addingTimeInterval(Double(b * 60)))
    }

    func conflict(for slot: SportsVenueSlot) -> String? {
        let range = slot.timeRange.split(separator: "-").map(String.init)
        guard range.count == 2, let date = NotificationManager.parseStartDate(dateText: slot.dateText, timeRange: "00:00")
        else { return "请核对时段" }
        return conflict(day: date, start: range[0], end: range[1])
    }

    func meetsDuration(start: String, end: String) -> Bool {
        guard settings.requireFullDuration else { return true }
        guard let a = LibrarySlotBuilder.parseHHMM(start), let b = LibrarySlotBuilder.parseHHMM(end) else { return false }
        return b - a >= settings.defaultBookingMinutes
    }

    func addToCalendar(_ item: MyReservationItem) {
        guard !AppRuntime.isIsolated, !item.isMockData, [.upcoming, .active].contains(item.status),
              let owner = currentHistoryOwner(item), let entry = AgendaEntry.reservation(item), entry.end > .now else {
            inform("请先同步并确认这条预约"); return
        }
        Task {
            let message = await shortcuts.add(entry, for: "\(owner).\(item.rowID).\(entry.start)") {
                self.currentHistoryOwner(item) == owner
            }
            inform(message)
        }
    }

    static func targetDay(for start: Date, nextWeek: Bool, now: Date) -> Date {
        let c = CommunityScheduleClock.calendar
        let today = c.startOfDay(for: now)
        if nextWeek {
            // Week starts Monday on the academic timetable, independent of the Mac's locale.
            let target = (c.component(.weekday, from: start) + 5) % 7
            let current = (c.component(.weekday, from: today) + 5) % 7
            return c.date(byAdding: .day, value: 7 + target - current, to: today)!
        }
        let time = start.timeIntervalSince(c.startOfDay(for: start))
        return today.addingTimeInterval(time) > now ? today : today.addingTimeInterval(86400)
    }

    func repeatBooking(_ item: MyReservationItem, nextWeek: Bool) {
        guard let start = item.startDate, let end = item.endDate, let workspace else {
            inform("学校未提供完整时间，无法复用"); return
        }
        let c = CommunityScheduleClock.calendar
        let day = Self.targetDay(for: start, nextWeek: nextWeek, now: .now)
        let campus: Campus = item.location.contains("丽湖") ? .lihu : item.location.contains("粤海") ? .yuehai : settings.defaultCampus
        let from = Int(start.timeIntervalSince(c.startOfDay(for: start)) / 60)
        let until = from + Int(end.timeIntervalSince(start) / 60)
        if item.system == .sports {
            let sport = item.title.components(separatedBy: " · ").first ?? "全部"
            workspace.showSports(.init(campus: campus, sport: sport, mode: selectedSportsBookingMode,
                                        time: item.timeRange, venue: item.location), day: day)
        } else {
            guard until <= 1440 else { inform("跨日时段请到场地页重新选择"); return }
            finder.prepare(day: day, from: from, until: until, room: item.title, campus: campus)
            workspace.open(.finder)
        }
        inform("重新查询 \(CommunityScheduleClock.iso(day)) · \(item.timeRange)",
               detail: "请核对校区和场次。未开放或已占用时可调整条件。")
    }
}

struct CommunityRoute: Identifiable {
    let id = UUID()
    let venue: CommunityVenue
    let day: CommunityVenueDay
    let slots: [CommunityVenueSlot]
}

extension AssistantSession {
    func showLibrary(campus: Campus, date: Date, cabinID: String, start: String, end: String) {
        manager.selectedLibraryCampus = campus
        manager.selectedLibraryDate = CommunityScheduleClock.calendar.startOfDay(for: date)
        manager.selectedLibraryCategoryId = nil
        manager.libraryBrowsing = LibraryBrowsingState()
        let query = manager.libraryQuery
        open(.library)
        Task {
            await manager.refreshLibrary()
            guard tab == .library, manager.libraryQuery == query, manager.libraryBrowsing.selectedID == nil else { return }
            guard case .loaded(let snapshot, _, _) = manager.libraryState,
                  let choice = LibraryBookingSelection.results(in: snapshot, category: nil, capacity: nil,
                    period: .all, onlyAvailable: true).first(where: {
                        $0.cabin.id == cabinID && $0.slot.startTime <= start && $0.slot.endTime >= end
                    }), start < end else {
                manager.inform("这个时段暂不可选，请核对最新余量")
                return
            }
            manager.libraryBrowsing.draft = .init(selectionID: choice.id, start: start, end: end)
            manager.libraryBrowsing.selectedID = choice.id
        }
    }

    func showCommunity(venue: CommunityVenue, day: CommunityVenueDay, slots: [CommunityVenueSlot]) {
        communityRoute = .init(venue: venue, day: day, slots: slots)
        open(.communitySpaces)
    }

    func showSports(_ favorite: SportsFavorite, day: Date = Date()) {
        manager.selectedSportsCampus = favorite.campus
        manager.selectedSportsDate = CommunityScheduleClock.calendar.startOfDay(for: day)
        manager.selectedSportsBookingMode = favorite.mode
        manager.selectedSportType = favorite.sport
        manager.selectedSportsTimeRange = favorite.time
        manager.selectedVenueName = "全部"
        manager.sportsBrowsing.selectedID = nil
        let requested = manager.sportsQuery
        open(.sports)
        Task {
            await manager.refreshSports()
            guard tab == .sports, case .loaded(let snapshot, _, _) = manager.sportsState,
                  snapshot.campus == requested.campus, snapshot.activeSportType == requested.sport,
                  snapshot.date == requested.date, snapshot.selectedTimeRange == requested.time,
                  favorite.venue != "全部" else { return }
            if snapshot.venues.contains(favorite.venue) { manager.selectedVenueName = favorite.venue }
            else { manager.inform("原场馆未匹配，已展示这个时段的全部场馆") }
        }
    }
}
