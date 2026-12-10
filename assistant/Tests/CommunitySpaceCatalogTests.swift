import XCTest
@testable import SZUReservationAssistant

final class CommunitySpaceCatalogTests: XCTestCase {
    func testCatalogContainsTheObservedRoomsUnderTheCorrectCommunities() {
        let expected: [String: [String]] = [
            "时光社区": [
                "共享琴房1（有钢琴）", "共享琴房2（有钢琴）", "共享琴房3（无钢琴）",
                "网络面试间1", "网络面试间2", "网络面试间3"
            ],
            "文山湖社区": ["共享会议室1", "共享会议室2", "心晴小屋"],
            "沧海社区": ["共享会议室1", "共享会议室2", "网络面试间1", "网络面试间2", "网络面试间3", "心晴小屋"]
        ]
        let rooms = CommunitySpaceCatalog.all
        XCTAssertEqual(rooms.count, 15)
        XCTAssertEqual(Set(rooms.map(\.id)).count, rooms.count)
        XCTAssertEqual(Set(rooms.map(\.community)), Set(expected.keys))
        for (community, suffixes) in expected {
            let group = rooms.filter { $0.community == community }
            XCTAssertEqual(Set(group.map(\.name)), Set(suffixes.map { community + $0 }))
        }
    }

    func testPianoEquipmentIsKnownOnlyForMusicRooms() {
        let rooms = CommunitySpaceCatalog.all
        XCTAssertEqual(Set(rooms.filter { $0.hasPiano == true }.map(\.name)),
                       ["时光社区共享琴房1（有钢琴）", "时光社区共享琴房2（有钢琴）"])
        XCTAssertEqual(rooms.filter { $0.hasPiano == false }.map(\.name), ["时光社区共享琴房3（无钢琴）"])
        XCTAssertTrue(rooms.filter { $0.kind != .music }.allSatisfy { $0.hasPiano == nil })
    }

    func testFiltersLimitSearchToTheRequestedCommunityAndKind() {
        XCTAssertEqual(CommunitySpaceCatalog.results().map(\.id), CommunitySpaceCatalog.all.map(\.id))
        XCTAssertEqual(CommunitySpaceCatalog.results(kind: .music).count, 3)
        XCTAssertEqual(CommunitySpaceCatalog.results(kind: .interview).count, 6)
        XCTAssertEqual(CommunitySpaceCatalog.results(kind: .meeting).count, 4)
        XCTAssertEqual(CommunitySpaceCatalog.results(kind: .wellbeing).count, 2)
        XCTAssertEqual(CommunitySpaceCatalog.results(community: "沧海社区", kind: .interview, query: "间2").map(\.name),
                       ["沧海社区网络面试间2"])
        XCTAssertEqual(CommunitySpaceCatalog.results(query: "无钢琴").map(\.name), ["时光社区共享琴房3（无钢琴）"])
        XCTAssertEqual(CommunitySpaceCatalog.results(query: " 面试   沧海 ").count, 3)
        XCTAssertTrue(CommunitySpaceCatalog.results(community: "文山湖社区", kind: .interview).isEmpty)
        XCTAssertTrue(CommunitySpaceCatalog.results(query: "不存在的场地").isEmpty)
    }

    func testBookingLinksUseTheSchoolPortalAndTheObservedVenueIDs() throws {
        let rooms = CommunitySpaceCatalog.all
        let listURL = CommunitySpaceCatalog.officialListURL
        XCTAssertEqual(listURL.fragment, "/pages/booth/szu-booth-list")
        XCTAssertEqual(rooms.map(\.venueID), Array(1...15))
        let detailURLs = try rooms.map { room in
            let link = try XCTUnwrap(room.officialDetailURL)
            XCTAssertEqual(link.fragment, "/pages/booth/szu-booth-rule?id=\(room.venueID)")
            return link
        }
        XCTAssertEqual(Set(detailURLs).count, 15)
        for url in [listURL] + detailURLs {
            XCTAssertEqual(url.scheme, "http")
            XCTAssertEqual(url.host, "swzx.szu.edu.cn")
            XCTAssertNil(url.user)
            XCTAssertNil(url.password)
            XCTAssertNil(url.query)
        }
    }
}
