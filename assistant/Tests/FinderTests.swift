import XCTest
@testable import SZUReservationAssistant

final class FinderTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_796_832_000)
    private var now: Date { day.addingTimeInterval(-86_400) }
    private var query: FinderQuery { .init(day: day, from: 17 * 60, until: 20 * 60, minutes: 90) }
    private var venue: CommunityVenue {
        .init(id: 5, name: "时光社区网络面试间 2", campus: "粤海", community: "时光", typeName: "网络面试间",
              isOpen: true, samePersonMaxReservationPerDay: 4)
    }
    private func timetable(_ indices: [Int]) -> CommunityVenueDay {
        let slots = indices.map { i in
            CommunityVenueSlot(index: i, label: "示例", status: .available, startsAt: query.at(i * 30 - 10))
        }
        return .init(date: query.date, slots: slots)
    }
    private var library: LibraryScheduleSnapshot {
        let room = LibraryCabin(id: "7", name: "静音舱 7", floor: "3F", categoryId: 1, categoryName: "静音舱",
                                campus: .yuehai, spaceType: .silentPod, capacityGroup: .single,
                                slots: [.init(id: "1", startTime: "17:30", endTime: "20:00", status: .available)],
                                minimumParticipants: 1, minResvMinutes: 30, maxResvMinutes: 120)
        return .init(campus: .yuehai, date: day, categories: [], cabins: [room], isMockData: true)
    }

    func testSpanningEveningRespectsConflictsCapacityAndRule() throws {
        let inventory = FinderInventory(library: library)
        let all = inventory.results(for: query, now: now) { _, _ in false }
        XCTAssertEqual(all.first?.choices.first?.label, "17:30–19:00")
        let windows = try XCTUnwrap(all.first?.choices)
        XCTAssertTrue(windows.allSatisfy { (90...120).contains($0.end - $0.start) })
        let buffered = inventory.results(for: query, now: now) { a, _ in a < self.query.at(18 * 60) }
        XCTAssertEqual(buffered.first?.choices.first?.label, "18:00–19:30")
        let strict = inventory.results(for: query, now: now, libraryMinimum: 120) { _, _ in false }
        XCTAssertEqual(strict.first?.choices.first?.label, "17:30–19:30")
        var constrained = query
        constrained.party = .double
        XCTAssertTrue(inventory.results(for: constrained, now: now) { _, _ in false }.isEmpty)
        constrained = query
        constrained.campus = .lihu
        XCTAssertTrue(inventory.results(for: constrained, now: now) { _, _ in false }.isEmpty)
    }

    func testExactGapAfterClassBetweenQuarterHours() {
        let inventory = FinderInventory(library: library)
        let start = 17 * 60 + 40
        let rooms = inventory.results(for: query, now: now, extraStarts: [0, start, 1300]) { a, b in
            a < self.query.at(start) || b > self.query.at(start + 90)
        }
        XCTAssertEqual(rooms.first?.choices.map(\.label), ["17:40–19:10"])
    }

    func testCommunityOffsetsConsecutiveOnlyLeadAndDailyLimit() throws {
        let full = timetable([35, 36, 37, 38])
        let inventory = FinderInventory(community: [(venue, full)])
        let room = try XCTUnwrap(inventory.results(for: query, now: now) { _, _ in false }.first)
        let picked = try XCTUnwrap(room.snap(from: 19 * 60 + 20, to: 17 * 60 + 20))
        XCTAssertEqual(picked.label, "17:20–19:20")
        XCTAssertEqual(FinderRoom.slots(in: full, for: picked, query: query).map(\.index), [35, 36, 37, 38])
        let gap = timetable([35, 36, 38])
        XCTAssertTrue(FinderRoom.slots(in: gap, for: picked, query: query).isEmpty)
        XCTAssertTrue(FinderInventory(community: [(venue, gap)]).results(for: query, now: now) { _, _ in false }.isEmpty)
        XCTAssertTrue(inventory.results(for: query, now: query.at(16 * 60)) { _, _ in false }.isEmpty)
        var limited = venue
        limited.samePersonMaxReservationPerDay = 2
        XCTAssertTrue(FinderInventory(community: [(limited, full)]).results(for: query, now: now) { _, _ in false }.isEmpty)
    }

    func testPurposeCannotTurnInterviewIntoMeetingOrPracticeRoom() {
        var value = query
        for purpose: FinderPurpose in [.meeting, .music, .discuss, .quiet, .recite] {
            value.purpose = purpose
            XCTAssertFalse(value.matches(venue))
        }
        value.purpose = .interview
        XCTAssertTrue(value.matches(venue))
        value.room = "琴房"
        XCTAssertFalse(value.matches(venue))
        value.room = ""
        value.campus = .lihu
        XCTAssertFalse(value.matches(venue))
    }

    func testLocalTextFillsConditionsWithoutBooking() throws {
        let value = try XCTUnwrap(query.parsing("明天下午2点到5点，粤海讨论90分钟", now: now))
        XCTAssertEqual(value.day, day)
        XCTAssertEqual(value.from, 14 * 60)
        XCTAssertEqual(value.until, 17 * 60)
        XCTAssertEqual(value.minutes, 90)
        XCTAssertEqual(value.purpose, .discuss)
        let minute = try XCTUnwrap(query.parsing("丽湖 14:25-16:35 背书 1小时", now: now))
        XCTAssertEqual(minute.from, 865)
        XCTAssertEqual(minute.until, 995)
        XCTAssertEqual(minute.campus, .lihu)
        XCTAssertEqual(minute.minutes, 60)
        XCTAssertNil(query.parsing("25:00-28:00", now: now))
        XCTAssertNil(query.parsing("随便看看", now: now))
    }

    func testNaturalLanguageSilentPodUsesTomorrowAfternoonAndTwoHours() throws {
        let parsed = try XCTUnwrap(query.parsing("明天下午找个能待两小时的静音舱", now: now))
        XCTAssertEqual(parsed.day, day)
        XCTAssertEqual(parsed.from, 12 * 60)
        XCTAssertEqual(parsed.until, 18 * 60)
        XCTAssertEqual(parsed.minutes, 120)
        XCTAssertEqual(parsed.room, "静音舱")
        XCTAssertTrue(parsed.matches(library.cabins[0]))
        XCTAssertFalse(parsed.matches(venue))
        let other = try XCTUnwrap(query.parsing("明晚 18:45 - 20:30 90 分钟", now: now))
        XCTAssertEqual(other.until, 20 * 60 + 30)
        XCTAssertEqual(other.minutes, 90)
    }

    @MainActor func testRepeatUsesExactRoomAndFullWindowOnAnotherDay() {
        let namespace = "test.finder.\(UUID())"
        let defaults = UserDefaults(suiteName: namespace)!
        defer { defaults.removePersistentDomain(forName: namespace) }
        let store = SpaceFinderStore(defaults: defaults)
        store.query.campus = .lihu
        store.query.purpose = .music
        store.prepare(day: query.at(730), from: 1040, until: 1160, room: venue.name, campus: .yuehai)
        XCTAssertEqual(store.query.day, day)
        XCTAssertEqual(store.query.minutes, 120)
        XCTAssertTrue(store.needsSearch)
        let inventory = FinderInventory(library: library, community: [(venue, timetable([35, 36, 37, 38]))])
        let rooms = inventory.results(for: store.query, now: now) { _, _ in false }
        XCTAssertEqual(rooms.map(\.name), [venue.name])
        XCTAssertEqual(rooms.first?.choices.map(\.label), ["17:20–19:20"])
        store.prepare(day: day.addingTimeInterval(7 * 86400), from: 1040, until: 1160, room: venue.name)
        XCTAssertTrue(inventory.results(for: store.query, now: now) { _, _ in false }.isEmpty)
        store.expire(at: day)
        XCTAssertEqual(store.query.day, day.addingTimeInterval(7 * 86400))
        store.expire(at: day.addingTimeInterval(8 * 86400))
        XCTAssertEqual(store.query.day, day.addingTimeInterval(8 * 86400))
        XCTAssertFalse(store.needsSearch)
        store.prepare(day: day, from: 600, until: 720, room: "示例社区讨论室", campus: .lihu)
        XCTAssertEqual(store.query.campus, .lihu)
    }

    func testWatchesThrottleBackOffExpireAndIgnoreCancelledOrders() {
        var watch = FinderWatch(id: "fixture", query: query, remindAt: nil)
        watch.lastChecked = now
        XCTAssertFalse(watch.due(at: now.addingTimeInterval(599)))
        XCTAssertTrue(watch.due(at: now.addingTimeInterval(600)))
        watch.failedChecks = 3
        XCTAssertFalse(watch.due(at: now.addingTimeInterval(3599)))
        XCTAssertTrue(watch.due(at: now.addingTimeInterval(3600)))
        XCTAssertFalse(watch.due(at: query.at(query.until - query.minutes)))
        watch.notified = true
        XCTAssertFalse(watch.due(at: now.addingTimeInterval(7200)))
        watch.remember(.init(community: [(venue, timetable([35, 36, 37]))]))
        func item(_ times: String, status: ReservationRecordStatus = .upcoming, room: String? = nil) -> MyReservationItem {
            MyReservationItem(id: times, system: .community, title: room ?? venue.name, location: "粤海", dateText: query.date,
                              timeRange: times, status: status, officialURL: CommunitySpaceCatalog.officialListURL, isMockData: false)
        }
        let first = [item("17:20-17:50"), item("17:50-18:20")]
        XCTAssertFalse(watch.fulfilled(by: first + [item("18:20-18:50", status: .cancelled)]))
        XCTAssertFalse(watch.fulfilled(by: first + [item("18:20-18:50", room: "另一房间")]))
        XCTAssertFalse(watch.fulfilled(by: first + [item("18:50-19:20")]))
        XCTAssertTrue(watch.fulfilled(by: first + [item("18:20-18:50")]))
    }

    @MainActor func testSavedConditionsSurviveRestartAndStayAccountScoped() throws {
        let namespace = "test.finder.\(UUID())"
        let defaults = UserDefaults(suiteName: namespace)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(namespace)
        defer { defaults.removePersistentDomain(forName: namespace); try? FileManager.default.removeItem(at: dir) }
        let auth = AuthenticationManager(localStore: LocalSecretStore(directory: dir), defaults: defaults)
        auth.saveLibrarySession(token: "fixture", accountHint: nil, accNo: 11)
        let store = SpaceFinderStore(defaults: defaults)
        store.alignAccount(auth)
        store.query = query
        store.saveFavorite("晚间自习", now: now)
        let id = try XCTUnwrap(store.favorites.first?.id)
        let watch = FinderWatch(id: "watch", query: query, remindAt: nil)
        defaults.set(try JSONEncoder().encode([watch]), forKey: "finder.watches.v1")
        let restarted = SpaceFinderStore(defaults: defaults)
        restarted.alignAccount(auth)
        restarted.applyFavorite(id, now: day)
        XCTAssertEqual(restarted.query.day, day.addingTimeInterval(86400))
        XCTAssertTrue(restarted.needsSearch)
        restarted.openNotice("watch")
        XCTAssertEqual(restarted.query, query)
        XCTAssertTrue(restarted.needsSearch)
        auth.saveLibrarySession(token: "different", accountHint: nil, accNo: 22)
        restarted.alignAccount(auth)
        XCTAssertTrue(restarted.favorites.isEmpty)
        XCTAssertTrue(restarted.watches.isEmpty)
        XCTAssertFalse(restarted.needsSearch)
        auth.saveLibrarySession(token: "original", accountHint: nil, accNo: 11)
        restarted.alignAccount(auth)
        XCTAssertEqual(restarted.favorites.first?.id, id)
        XCTAssertTrue(restarted.watches.isEmpty)
        restarted.deleteFavorite(id)
        XCTAssertTrue(SpaceFinderStore(defaults: defaults).favorites.isEmpty)
    }

    @MainActor func testIsolatedSearchRechecksTheRequestedDayAndClearsOldRows() async {
        let namespace = "test.finder.\(UUID())"
        let defaults = UserDefaults(suiteName: namespace)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(namespace)
        defer { defaults.removePersistentDomain(forName: namespace); try? FileManager.default.removeItem(at: dir) }
        let manager = ReservationManager(libraryProvider: MockLibraryProvider(), sportsProvider: MockSportsProvider(),
            settings: SettingsStore(defaults: defaults), networkMonitor: NetworkMonitor(),
            authManager: AuthenticationManager(localStore: LocalSecretStore(directory: dir), defaults: defaults),
            cacheManager: CacheManager(directoryURL: dir))
        let store = manager.finder
        let tomorrow = CommunityScheduleClock.calendar.startOfDay(for: Date()).addingTimeInterval(86400)
        store.prepare(day: tomorrow, from: 8 * 60 + 30, until: 10 * 60, room: "S301", campus: .yuehai)
        XCTAssertEqual(store.query.minutes, 90)
        await store.search(manager: manager)
        XCTAssertEqual(store.rooms.first?.choices.first?.label, "08:30–10:00")
        store.query.purpose = .music
        XCTAssertNil(store.checked)
        XCTAssertTrue(store.rooms.isEmpty)
        await store.subscribe(manager: manager)
        XCTAssertTrue(store.watches.isEmpty)
    }
}
