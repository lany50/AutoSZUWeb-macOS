import XCTest
@testable import SZUReservationAssistant

@MainActor
final class PlannerIntegrationTests: XCTestCase {
    private func date(_ day: String, _ time: String = "00:00") -> Date {
        NotificationManager.parseStartDate(dateText: day, timeRange: time)!
    }

    private func makeManager() -> ReservationManager {
        let key = "planner.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = SettingsStore(defaults: defaults)
        settings.autoRefreshMinutes = 0
        return ReservationManager(libraryProvider: MockLibraryProvider(), sportsProvider: MockSportsProvider(), settings: settings,
            networkMonitor: NetworkMonitor(), authManager: AuthenticationManager(localStore: .init(directory: root), defaults: defaults),
            cacheManager: CacheManager(directoryURL: root), notificationManager: NotificationManager(defaults: defaults))
    }

    func testFoldedWeeklyICSWithExceptionAndTimeZones() throws {
        let input = """
        BEGIN:VCALENDAR
        BEGIN:VEVENT
        DTSTART;TZID=Asia/Shanghai:20261207T080000
        DTEND;TZID=Asia/Shanghai:20261207T093500
        SUMMARY:英语
         听力
        LOCATION:教室\\,A
        RRULE:FREQ=WEEKLY;BYDAY=MO,WE;INTERVAL=2;COUNT=5
        EXDATE;TZID=Asia/Shanghai:20261209T080000
        END:VEVENT
        BEGIN:VEVENT
        DTSTART:20261201T050000Z
        DURATION:PT1H30M
        SUMMARY:家教
        END:VEVENT
        END:VCALENDAR
        """
        let parsed = try TimetableReader.events(input.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(parsed.count, 5)
        XCTAssertEqual(parsed[0].times, "13:00–14:30")
        XCTAssertEqual(parsed[1].title, "英语听力")
        XCTAssertEqual(parsed[1].location, "教室,A")
        XCTAssertEqual(parsed[2].start, date("2026-12-21", "08:00"))
        XCTAssertEqual(parsed[4].end, date("2027-01-04", "09:35"))
    }

    func testRejectBadEventsAndUnsupportedRecurrences() throws {
        let base = "BEGIN:VEVENT\nDTSTART:20261201T090000\nDTEND:20261201T100000\n"
        for extra in ["RRULE:FREQ=MONTHLY", "RRULE:FREQ=WEEKLY;INTERVAL=0", "RECURRENCE-ID:20261201T090000",
                      "RDATE:20261204T090000", "STATUS:CANCELLED", "RRULE:FREQ=WEEKLY;BYDAY=XXXX"] {
            XCTAssertThrowsError(try TimetableReader.events(base + extra + "\nEND:VEVENT"))
        }
        XCTAssertThrowsError(try TimetableReader.events(base.replacingOccurrences(of: "T100000", with: "T300000") + "END:VEVENT"))
        let dated = try TimetableReader.events(base + "RRULE:FREQ=DAILY;UNTIL=20261203\nEND:VEVENT")
        XCTAssertEqual(dated.count, 3)
    }

    func testLocalClassroomsOnlyAndStorageRoundTrip() throws {
        let manager = makeManager()
        let sample = "2026-12-14,14:00,16:00,粤海,教学楼101"
        let entries = try TimetableReader.rooms("日期,开始,结束,校区,教室\n\(sample)\n\(sample)\n")
        XCTAssertEqual(entries.count, 1)
        XCTAssertThrowsError(try TimetableReader.rooms("2026-12-14,14:00,13:55,粤海,教学楼101"))
        manager.agenda.replace(entries, rooms: true)
        manager.agenda.companions = [entries]
        manager.agenda.buffer = 10
        let previous = Timetable(defaults: manager.settings.preferencesDefaults)
        XCTAssertEqual(previous.classrooms, entries)
        XCTAssertEqual(previous.buffer, 10)
        XCTAssertTrue(previous.companions.isEmpty)
        XCTAssertTrue(previous.courses.isEmpty)
        previous.replace([], rooms: true)
        XCTAssertTrue(Timetable(defaults: manager.settings.preferencesDefaults).classrooms.isEmpty)
    }

    func testMergeOverlappingSchedulesAndWalkingTime() {
        let day = "2026-12-14"
        func block(_ start: String, _ end: String) -> AgendaEntry {
            .init(title: "课程", location: "示例", start: date(day, start), end: date(day, end))
        }
        let entries = [block("14:00","16:00"), block("09:00","10:00"), block("14:30","15:00"), block("16:15","16:45")]
        let gaps = Timetable.gaps(on: date(day), after: date(day, "08:30"), entries: entries, buffer: 10)
        XCTAssertEqual(gaps, [.init(start: date(day, "10:10"), end: date(day, "13:50")),
                              .init(start: date(day, "16:55"), end: date(day, "22:00"))])
        XCTAssertEqual(Timetable.gaps(on: date(day), after: date("2026-12-15"), entries: [], buffer: 0), [])
        let manager = makeManager()
        manager.agenda.replace(entries)
        XCTAssertNil(manager.conflict(day: date(day), start: "10:00", end: "14:00"))
        manager.agenda.buffer = 10
        XCTAssertNotNil(manager.conflict(day: date(day), start: "10:00", end: "14:00"))
        manager.agenda.companions = [[block("11:00", "12:00")]]
        XCTAssertNotNil(manager.conflict(day: date(day), start: "11:15", end: "11:45"))
        XCTAssertNil(manager.conflict(day: date(day), start: "12:10", end: "13:50"))
    }

    func testAcrossMidnightResetsExpiredSelectionOnly() {
        let manager = makeManager()
        manager.selectedLibraryDate = date("2026-12-10")
        manager.libraryBrowsing.selectedID = "yesterday"
        manager.libraryBrowsing.draft = .init(selectionID: "yesterday", start: "11:00", end: "12:00")
        manager.selectedSportsDate = date("2026-12-12")
        manager.selectedSportsTimeRange = "18:00-19:00"
        XCTAssertTrue(manager.normalizeDates(now: date("2026-12-11", "00:01")))
        XCTAssertEqual(manager.selectedLibraryDate, date("2026-12-11"))
        XCTAssertNil(manager.libraryBrowsing.draft)
        XCTAssertNil(manager.libraryBrowsing.selectedID)
        XCTAssertEqual(manager.selectedSportsDate, date("2026-12-12"))
        XCTAssertEqual(manager.selectedSportsTimeRange, "18:00-19:00")
        XCTAssertFalse(manager.normalizeDates(now: date("2026-12-11", "00:02")))
    }

    func testCurrentSlotCountdownEndExclusiveAndOvernight() {
        let order = MyReservationItem(id: "test", system: .community, title: "会议室", location: "社区",
            dateText: "2026-12-10", timeRange: "23:30-00:30", status: .upcoming,
            officialURL: CommunitySpaceCatalog.officialListURL, isMockData: true)
        XCTAssertNil(MenuBarPopoverView.countdown(in: [order], now: date("2026-12-10", "22:59")))
        XCTAssertEqual(MenuBarPopoverView.countdown(in: [order], now: date("2026-12-10", "23:24")), "6分")
        XCTAssertNotNil(MenuBarPopoverView.currentReservation(in: [order], now: date("2026-12-11", "00:18")))
        XCTAssertNil(MenuBarPopoverView.currentReservation(in: [order], now: date("2026-12-11", "00:30")))
    }

    func testEnergySavingAndNetworkOnlyLeaveVenueQueriesIdle() async {
        let manager = makeManager()
        manager.settings.backgroundMode = .energySaving
        await manager.configureBackground()
        XCTAssertEqual(manager.myReservationsState.payload?.count, 2)
        XCTAssertNil(manager.libraryState.payload)
        XCTAssertNil(manager.sportsState.payload)
        manager.settings.backgroundMode = .networkOnly
        await manager.configureBackground()
        XCTAssertFalse(manager.networkMonitor.backgroundProbesEnabled)
        XCTAssertEqual(manager.myReservationsState.payload?.count, 2)
        XCTAssertTrue(manager.staleReservationSources.contains(.sports))
        XCTAssertNil(manager.menuCountdown)
    }

    func testBookingConflictWithSyncedOrdersAndStaleNotificationIdentity() async throws {
        let manager = makeManager()
        var owner: String?
        manager.notificationManager.observeSync = { owner = $0.owners[.library] }
        await manager.refreshMyReservations()
        let row = try XCTUnwrap(manager.myReservationsState.payload?.first(where: { $0.system == .library }))
        let a = try XCTUnwrap(row.startDate)
        let b = try XCTUnwrap(row.endDate)
        XCTAssertNotNil(manager.scheduleConflict(start: a, end: b))
        XCTAssertNil(manager.scheduleConflict(start: b, end: b.addingTimeInterval(120)))
        XCTAssertNil(manager.verifiedNotificationRow(row.rowID, owner: "wrong"))
        XCTAssertEqual(manager.verifiedNotificationRow(row.rowID, owner: try XCTUnwrap(owner)), row.rowID)
        manager.settings.backgroundMode = .networkOnly
        await manager.configureBackground()
        XCTAssertNil(manager.verifiedNotificationRow(row.rowID, owner: try XCTUnwrap(owner)))
    }

    func testRepeatingNextWeekUsesMondayAsBoundary() {
        let now = date("2026-12-07", "15:00")
        let original = date("2026-12-02", "14:00")
        XCTAssertEqual(ReservationManager.targetDay(for: original, nextWeek: true, now: now), date("2026-12-16"))
        XCTAssertEqual(ReservationManager.targetDay(for: original, nextWeek: false, now: now), date("2026-12-08"))
    }

    func testSportsFavoritesAndFullDurationPolicy() {
        let manager = makeManager()
        manager.settings.requireFullDuration = true
        manager.settings.defaultBookingMinutes = 120
        XCTAssertFalse(manager.meetsDuration(start: "15:30", end: "17:00"))
        XCTAssertTrue(manager.meetsDuration(start: "15:00", end: "17:00"))
        manager.selectedSportType = "羽毛球"
        manager.selectedSportsTimeRange = "19:00-20:00"
        let saved = manager.sportsFavorite
        manager.shortcuts.toggle(saved)
        let reloaded = BookingShortcuts(defaults: manager.settings.preferencesDefaults)
        XCTAssertTrue(reloaded.sports.isEmpty)
        let another = ReservationManager(libraryProvider: MockLibraryProvider(), sportsProvider: MockSportsProvider(),
            settings: manager.settings, networkMonitor: NetworkMonitor(), authManager: manager.authManager,
            cacheManager: manager.cacheManager)
        XCTAssertEqual(another.shortcuts.sports, [saved])
        another.shortcuts.switchAccount("other")
        XCTAssertTrue(another.shortcuts.sports.isEmpty)
        manager.shortcuts.toggle(saved)
        XCTAssertTrue(manager.shortcuts.sports.isEmpty)
    }
}
