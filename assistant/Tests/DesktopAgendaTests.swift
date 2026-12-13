import AppKit
import XCTest
@testable import SZUReservationAssistant

@MainActor
final class DesktopAgendaTests: XCTestCase {
    private let day = "2026-12-12"
    private var now: Date { NotificationManager.parseStartDate(dateText: day, timeRange: "11:00")! }

    private func booking(_ time: String, _ status: ReservationRecordStatus, _ title: String) -> MyReservationItem {
        MyReservationItem(id: "hidden-id", system: .sports, title: title, location: "体育馆",
                          dateText: day, timeRange: time, status: status, priceText: "hidden-price",
                          paymentOrderID: "hidden-order", officialURL: SportsVenueSlot.myBookingURL, isMockData: true)
    }

    func testDesktopUsesCurrentCourseAndUpcomingConfirmedBookingOnly() {
        let current = AgendaEntry(title: "口译", location: "教学楼", start: now, end: now.addingTimeInterval(3600))
        let later = AgendaEntry(title: "写作", location: "", start: now.addingTimeInterval(5400), end: now.addingTimeInterval(7200))
        let tomorrow = AgendaEntry(title: "明天的课", location: "", start: now.addingTimeInterval(86400),
                                   end: now.addingTimeInterval(90000))
        let bookings = [
            booking("12:00-13:00", .pendingPayment, "待支付"),
            booking("12:00-13:00", .unverified, "待确认"),
            booking("12:00-13:00", .cancelled, "已取消"),
            booking("14:00-15:00", .upcoming, "网球"),
            booking("13:00-14:00", .upcoming, "羽毛球")
        ]
        let card = DesktopAgendaSummary(courses: [later, tomorrow, current],
                                        orders: .loaded(data: bookings, updatedAt: now, source: .live),
                                        staleSources: [], mode: .full, now: now)
        XCTAssertEqual(card.course.title, "口译")
        XCTAssertTrue(card.course.label.contains("2 节"))
        XCTAssertEqual(card.booking.title, "羽毛球")
        XCTAssertTrue(card.booking.detail.contains("13:00-14:00"))
        XCTAssertFalse(String(describing: card).contains("hidden-"))
        XCTAssertFalse(card.needsSync)
    }

    func testOldOrPausedBookingsCannotLookUpToDate() {
        let cached = [booking("12:00-13:00", .upcoming, "网球")]
        let old = DesktopAgendaSummary(courses: [], orders: .loaded(data: cached, updatedAt: now.addingTimeInterval(-3600), source: .live),
                                       staleSources: [], mode: .full, now: now)
        XCTAssertTrue(old.needsSync)
        XCTAssertTrue(old.booking.label.contains("上次同步"))
        XCTAssertEqual(old.course.title, "尚未导入课表")
        let paused = DesktopAgendaSummary(courses: [], orders: .idle, staleSources: [], mode: .networkOnly, now: now)
        XCTAssertTrue(paused.needsSync)
        XCTAssertTrue(paused.booking.title.contains("暂停"))
        let partial = DesktopAgendaSummary(courses: [], orders: .loaded(data: [], updatedAt: now, source: .live),
                                           staleSources: [.library], mode: .energySaving, now: now)
        XCTAssertEqual(partial.booking.title, "预约记录待更新")
        let failed = DesktopAgendaSummary(courses: [], orders: .failed(kind: .authExpired, message: "secret", cached: cached,
                                                                       lastUpdatedAt: now),
                                          staleSources: [], mode: .full, now: now)
        XCTAssertTrue(failed.needsSync)
        XCTAssertFalse(String(describing: failed).contains("secret"))
    }

    func testCardFitsExternalScreenAndReturnsAfterDisconnect() throws {
        let main = NSRect(x: 0, y: 34, width: 1440, height: 840)
        let secondary = NSRect(x: -1280, y: 0, width: 1280, height: 800)
        let saved = NSPoint(x: -900, y: 300)
        XCTAssertEqual(DesktopAgenda.fittedOrigin(saved, screens: [main, secondary]), saved)
        let edges = [saved, NSPoint(x: 1420, y: 830), NSPoint(x: -20, y: 0)]
        for point in edges {
            let fitted = try XCTUnwrap(DesktopAgenda.fittedOrigin(point, screens: [main]))
            XCTAssertTrue(main.contains(NSRect(origin: fitted, size: DesktopAgenda.size)))
        }
        XCTAssertNil(DesktopAgenda.fittedOrigin(nil, screens: []))
    }

    func testIsolatedHostCannotCreateDesktopWindow() throws {
        XCTAssertTrue(AppRuntime.isIsolated)
        let session = try XCTUnwrap(SZUAppDelegate.session)
        let original = session.tab
        DesktopAgenda.shared.setVisible(true, session: session)
        XCTAssertFalse(DesktopAgenda.shared.isVisible)
        XCTAssertEqual(session.tab, original)
    }
}
