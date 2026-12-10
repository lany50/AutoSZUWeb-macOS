import Foundation
import XCTest
@testable import SZUReservationAssistant

final class CommunityMultiSelectionTests: XCTestCase {
    // Thursday at midnight in Shanghai. Fixtures never access a user account or a school service.
    private let midnight = Date(timeIntervalSince1970: 1_796_832_000)
    private let firstDate = "2026-12-11"
    private let secondDate = "2026-12-12"

    private func venue(_ limit: Int? = 4, id: Int = 8) -> CommunityVenue {
        var result = CommunityVenue(id: id, name: "测试共享琴房", campus: "粤海", community: "时光", typeName: "共享琴房", isOpen: true)
        result.samePersonMaxReservationPerDay = limit
        return result
    }
    private func day(_ date: String, indices: [Int] = [16, 17, 21, 25, 34, 40],
                     reserved: Set<Int> = [], offset: Int = 0) -> CommunityVenueDay {
        let dayStart = midnight.addingTimeInterval((date == firstDate ? 1 : 2) * 86400)
        return .init(date: date, slots: indices.map { index in
            let minutes = index * 30 + offset
            let label = String(format: "%02d:%02d–%02d:%02d", minutes/60, minutes%60, (minutes+30)/60, (minutes+30)%60)
            return .init(index: index, label: label, status: reserved.contains(index) ? .reserved : .available,
                         startsAt: dayStart.addingTimeInterval(TimeInterval(minutes * 60)))
        })
    }

    func testFourAdjacentOrSeparateHalfHoursUseOriginalIndicesInTimeOrder() throws {
        let venue = venue(), tomorrow = day(firstDate, offset: -10)
        var draft = CommunitySlotDrafts(venueID: venue.id)
        for position in [3, 0, 4, 1] {
            XCTAssertEqual(draft.toggle(tomorrow.slots[position], day: tomorrow, venue: venue, now: midnight), .selected)
        }
        let picks = try XCTUnwrap(draft.confirmed(on: tomorrow, venue: venue, now: midnight))
        XCTAssertEqual(picks.map(\.index), [16, 17, 25, 34])
        XCTAssertEqual(picks.map(\.label), ["07:50–08:20", "08:20–08:50", "12:20–12:50", "16:50–17:20"])
        XCTAssertEqual(draft.toggle(tomorrow.slots[2], day: tomorrow, venue: venue, now: midnight), .limitReached)
        XCTAssertEqual(draft.selected(on: firstDate), picks)
        XCTAssertEqual(draft.toggle(tomorrow.slots[1], day: tomorrow, venue: venue, now: midnight), .removed)
        XCTAssertEqual(draft.toggle(tomorrow.slots[2], day: tomorrow, venue: venue, now: midnight), .selected)
        XCTAssertEqual(draft.confirmed(on: tomorrow, venue: venue, now: midnight)?.map(\.index), [16, 21, 25, 34])
    }

    func testDayDraftIsRestoredWhenSwitchingBackAndCanBeClearedIndependently() {
        let venue = venue(), tomorrow = day(firstDate), later = day(secondDate)
        var draft = CommunitySlotDrafts(venueID: venue.id)
        XCTAssertNil(draft.confirmed(on: tomorrow, venue: venue, now: midnight))
        XCTAssertEqual(draft.toggle(tomorrow.slots[0], day: tomorrow, venue: venue, now: midnight), .selected)
        XCTAssertEqual(draft.toggle(later.slots[0], day: later, venue: venue, now: midnight), .selected)
        XCTAssertEqual(draft.toggle(later.slots[4], day: later, venue: venue, now: midnight), .selected)
        XCTAssertEqual(draft.confirmed(on: tomorrow, venue: venue, now: midnight)?.map(\.index), [16])
        XCTAssertEqual(draft.confirmed(on: later, venue: venue, now: midnight)?.map(\.index), [16, 34])
        draft.clear(on: secondDate)
        XCTAssertNil(draft.confirmed(on: later, venue: venue, now: midnight))
        XCTAssertEqual(draft.selected(on: firstDate).map(\.index), [16])
        XCTAssertNil(CommunitySlotDrafts(venueID: venue.id).confirmed(on: tomorrow, venue: venue, now: midnight))
    }

    func testRefreshRemovesNewlyOccupiedMissingAndElapsedSlotsWithoutReplacingThem() {
        let venue = venue(), tomorrow = day(firstDate)
        var draft = CommunitySlotDrafts(venueID: venue.id)
        for slot in tomorrow.slots.prefix(4) {
            XCTAssertEqual(draft.toggle(slot, day: tomorrow, venue: venue, now: midnight), .selected)
        }
        let refreshed = day(firstDate, indices: [16, 17, 25, 34, 40], reserved: [17])
        let now = tomorrow.slots[0].startsAt
        // Fail closed before the refreshed UI re-renders. Never submit a silently shortened request.
        XCTAssertNil(draft.confirmed(on: refreshed, venue: venue, now: now))
        XCTAssertEqual(draft.reconcile(days: [refreshed], venue: venue, now: now), 3)
        XCTAssertEqual(draft.selected(on: firstDate).map(\.index), [25])
        XCTAssertEqual(draft.confirmed(on: refreshed, venue: venue, now: now)?.map(\.index), [25])
        XCTAssertEqual(draft.reconcile(days: [], venue: venue, now: now), 1)
        XCTAssertTrue(draft.selected(on: firstDate).isEmpty)
    }

    func testChangedOffsetAndReducedQuotaRequireReviewBeforeProceeding() {
        let venue = venue(), before = day(firstDate)
        var draft = CommunitySlotDrafts(venueID: venue.id)
        for slot in before.slots.prefix(4) { _ = draft.toggle(slot, day: before, venue: venue, now: midnight) }
        let newHours = day(firstDate, offset: -10)
        XCTAssertNil(draft.confirmed(on: newHours, venue: venue, now: midnight))
        var limited = venue
        limited.samePersonMaxReservationPerDay = 2
        XCTAssertNil(draft.confirmed(on: before, venue: limited, now: midnight))
        XCTAssertEqual(draft.reconcile(days: [before], venue: limited, now: midnight), 2)
        XCTAssertEqual(draft.confirmed(on: before, venue: limited, now: midnight)?.map(\.index), [16, 17])
        XCTAssertEqual(draft.reconcile(days: [newHours], venue: limited, now: midnight), 2)
        XCTAssertTrue(draft.selected(on: firstDate).isEmpty)
    }

    func testSchoolLimitNeverExceedsFourAndClosedSlotsCannotEnterDraft() {
        for (given, expected) in [(nil, 2), (-1, 0), (0, 0), (1, 1), (3, 3), (4, 4), (8, 4)] {
            let venue = venue(given), tomorrow = day(firstDate)
            var draft = CommunitySlotDrafts(venueID: venue.id)
            XCTAssertEqual(venue.dailySlotLimit, expected)
            for slot in tomorrow.slots {
                _ = draft.toggle(slot, day: tomorrow, venue: venue, now: midnight)
            }
            XCTAssertEqual(draft.selected(on: firstDate).count, expected)
        }
        let venue = venue(), updated = day(firstDate, reserved: [16])
        var draft = CommunitySlotDrafts(venueID: venue.id)
        XCTAssertEqual(draft.toggle(updated.slots[0], day: updated, venue: venue, now: midnight), .unavailable)
        XCTAssertNil(draft.confirmed(on: updated, venue: venue, now: midnight))
    }
}
