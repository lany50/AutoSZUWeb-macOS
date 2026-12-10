import XCTest
@testable import SZUReservationAssistant

@MainActor
final class MenuAndPreviewTests: XCTestCase {
    func testNextBookingSkipsHistoryAndOrdersRequiringPayment() throws {
        let formatter = ISO8601DateFormatter()
        let now = try XCTUnwrap(formatter.date(from: "2026-12-10T08:00:00Z"))
        func item(_ id: String, _ time: String, _ status: ReservationRecordStatus) -> MyReservationItem {
            MyReservationItem(id: id, system: .sports, title: "示例", location: "测试场地", dateText: "2026-12-10",
                              timeRange: time, status: status, officialURL: SportsVenueSlot.myBookingURL, isMockData: true)
        }
        let items = [
            item("late", "20:00-21:00", .upcoming), item("due", "16:30-17:00", .pendingPayment),
            item("ended", "14:00-15:00", .upcoming), item("next", "18:00-19:00", .upcoming)
        ]
        XCTAssertEqual(MenuBarPopoverView.nextReservation(in: items, now: now)?.id, "next")
        XCTAssertNil(MenuBarPopoverView.nextReservation(in: [items[1], items[2]], now: now))
    }

    func testOfflineProvidersExposeBookableResourcesUnderTheRequestedFilters() async throws {
        let library = MockLibraryProvider()
        let date = Calendar.current.startOfDay(for: Date()).addingTimeInterval(86_400)
        let rooms = try await library.fetchSchedule(campus: .yuehai, date: date, categoryId: 100570815)
        let choices = LibraryBookingSelection.results(in: rooms, category: 100570815, capacity: .group,
                                                     period: .evening, onlyAvailable: true)
        let choice = try XCTUnwrap(choices.first)
        XCTAssertTrue(choices.allSatisfy { $0.cabin.capacityGroup == .group && $0.slot.startTime >= "18:00" })
        XCTAssertNotNil(Int(choice.cabin.id))

        let sports = MockSportsProvider()
        let courts = try await sports.fetchSchedule(campus: .yuehai, date: date, sportType: "羽毛球",
                                                   bookingMode: .package, selectedTimeRange: "19:00-20:00")
        XCTAssertEqual(courts.selectedTimeRange, "19:00-20:00")
        XCTAssertTrue(courts.slots.contains(where: \.canDirectBook))
        XCTAssertTrue(courts.slots.allSatisfy { $0.sportType == "羽毛球" && $0.timeRange == "19:00-20:00" })
    }

    func testOldCampusHeartbeatCannotStillSayOnline() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var snapshot = CampusNetworkSnapshot()
        snapshot.state = .online
        snapshot.updatedAt = date
        XCTAssertEqual(snapshot.displaySnapshot(at: date.addingTimeInterval(30)).state, .online)
        XCTAssertEqual(snapshot.displaySnapshot(at: date.addingTimeInterval(90)).state, .attention)
    }

    func testTestHostCannotProbeCampusOrChangeLoginItem() async {
        XCTAssertTrue(AppRuntime.isIsolated)
        let network = NetworkMonitor()
        network.start()
        await network.probeCampusNetwork()
        XCTAssertNil(network.lastCheckedAt)
        let loginItem = LaunchAtLoginManager()
        loginItem.setEnabled(true)
        XCTAssertFalse(loginItem.isEnabled)
    }
}
