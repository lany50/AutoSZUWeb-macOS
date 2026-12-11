import XCTest
@testable import SZUReservationAssistant

final class LibraryLiveParserTests: XCTestCase {
    private let shanghaiTZ = TimeZone(identifier: "Asia/Shanghai")!

    func testDecodeRealSZURoomMenuJSON() throws {
        let json = """
        {
          "code": 0,
          "message": "查询成功",
          "data": [
            {
              "id": 1,
              "name": "粤海校区",
              "spanDay": false,
              "children": [
                {"id": 100570809, "name": "三楼静音舱（南馆）", "spanDay": false},
                {"id": 100570815, "name": "四楼研讨间（南馆）", "spanDay": false}
              ]
            },
            {
              "id": 2,
              "name": "丽湖校区",
              "spanDay": false,
              "children": [
                {"id": 100570808, "name": "静音舱", "spanDay": false},
                {"id": 100570804, "name": "三楼研讨空间（中央图书馆创新学习空间D3）", "spanDay": false}
              ]
            }
          ]
        }
        """

        let envelope = try JSONDecoder().decode(ICApiEnvelope<[ICRoomMenuCampusDTO]>.self, from: Data(json.utf8))
        XCTAssertEqual(envelope.code, 0)
        XCTAssertEqual(envelope.data?.count, 2)
        XCTAssertEqual(LibraryCategoryMetadata.inferSpaceType(from: "三楼静音舱（南馆）"), .silentPod)
        XCTAssertEqual(LibraryCategoryMetadata.inferFloor(from: "三楼静音舱（南馆）"), "南馆 3F")
        XCTAssertEqual(LibraryCategoryMetadata.inferSpaceType(from: "四楼研讨间（南馆）"), .discussionRoom)
        XCTAssertEqual(LibraryCategoryMetadata.inferFloor(from: "三楼研讨空间（中央图书馆创新学习空间D3）"), "3F·D3")
    }

    func testSlotBuilderSlicesPastReservedEndedAndAvailableWindows() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghaiTZ
        let targetDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 0, minute: 0))!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 9, minute: 30))!

        let reserveJSON = """
        [
          {"startTime": "2026-12-09 10:00:00", "endTime": "2026-12-09 12:00:00", "resvStatus": 2},
          {"startTime": "2026-12-09 12:30:00", "endTime": "2026-12-09 13:30:00", "resvStatus": 130},
          {"startTime": "2026-12-09 14:00:00", "endTime": "2026-12-09 16:00:00", "resvStatus": 4}
        ]
        """
        let spans = try JSONDecoder().decode([ICReserveSpanDTO].self, from: Data(reserveJSON.utf8))
        XCTAssertTrue(spans[1].isEndedOrInactive, "Bitmask 128 should mark ended reservations as inactive")
        XCTAssertFalse(spans[0].isEndedOrInactive)

        let openJSON = """
        [{"openStartTime": "08:30", "openEndTime": "22:00"}]
        """
        let openTimes = try JSONDecoder().decode([ICOpenTimeDTO].self, from: Data(openJSON.utf8))

        let slots = LibrarySlotBuilder.buildSlots(
            devId: 901,
            openTimes: openTimes,
            fallbackOpenStart: nil,
            fallbackOpenEnd: nil,
            reservations: spans,
            targetDate: targetDate,
            now: now,
            timeZone: shanghaiTZ
        )

        XCTAssertEqual(slots.map(\.rangeText), [
            "08:30-09:30",
            "09:30-10:00",
            "10:00-12:00",
            "12:00-14:00",
            "14:00-16:00",
            "16:00-22:00",
        ])
        XCTAssertEqual(slots.map(\.status), [
            .unavailable,
            .available,
            .reserved,
            .available,
            .reserved,
            .available,
        ])
    }

    func testSlotBuilderClosedDayReturnsExplicitUnavailable() {
        let slots = LibrarySlotBuilder.buildSlots(
            devId: 902,
            openTimes: [],
            fallbackOpenStart: nil,
            fallbackOpenEnd: nil,
            reservations: nil,
            targetDate: Date(),
            now: Date(),
            timeZone: shanghaiTZ
        )
        XCTAssertEqual(slots.count, 1)
        XCTAssertEqual(slots[0].status, .unavailable)
        XCTAssertEqual(slots[0].note, "当日未开放")
    }

    func testTomorrowSlotsMarkedUnavailableWhenEarliestResvTimeIsTodayOnly() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghaiTZ
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 22, minute: 45))!
        let tomorrow = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 0, minute: 0))!
        let openTimes = try JSONDecoder().decode([ICOpenTimeDTO].self, from: Data(#"[{"openStartTime":"08:30","openEndTime":"22:00"}]"#.utf8))
        let rule = ICResvRuleDTO(earliestResvTime: 0, latestResvTime: 0, minResvTime: 60, maxResvTime: 180)

        let slots = LibrarySlotBuilder.buildSlots(
            devId: 903,
            openTimes: openTimes,
            fallbackOpenStart: nil,
            fallbackOpenEnd: nil,
            reservations: [],
            resvRule: rule,
            onlyView: false,
            targetDate: tomorrow,
            now: now,
            timeZone: shanghaiTZ
        )

        XCTAssertEqual(slots.count, 1)
        XCTAssertEqual(slots[0].status, .unavailable)
        XCTAssertEqual(slots[0].note, "未到开放时间")
    }

    func testPartialHorizonSplitsTomorrowAtExactCutoffMinute() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghaiTZ
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 22, minute: 0))!
        let tomorrow = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 0, minute: 0))!
        let openTimes = try JSONDecoder().decode([ICOpenTimeDTO].self, from: Data(#"[{"openStartTime":"08:30","openEndTime":"22:00"}]"#.utf8))
        // 720 min = 12 hours ahead of 22:00 -> tomorrow 10:00
        let rule = ICResvRuleDTO(earliestResvTime: 720, latestResvTime: 0, minResvTime: 60, maxResvTime: 180)

        let slots = LibrarySlotBuilder.buildSlots(
            devId: 904,
            openTimes: openTimes,
            fallbackOpenStart: nil,
            fallbackOpenEnd: nil,
            reservations: [],
            resvRule: rule,
            onlyView: false,
            targetDate: tomorrow,
            now: now,
            timeZone: shanghaiTZ
        )

        XCTAssertEqual(slots.map(\.rangeText), ["08:30-10:00", "10:00-22:00"])
        XCTAssertEqual(slots.map(\.status), [.available, .unavailable])
        XCTAssertEqual(slots[1].note, "未到开放时间")
    }

    func testOnlyViewMarksAllSlotsUnavailable() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghaiTZ
        let tomorrow = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 0, minute: 0))!
        let openTimes = try JSONDecoder().decode([ICOpenTimeDTO].self, from: Data(#"[{"openStartTime":"08:30","openEndTime":"22:00"}]"#.utf8))

        let slots = LibrarySlotBuilder.buildSlots(
            devId: 905,
            openTimes: openTimes,
            fallbackOpenStart: nil,
            fallbackOpenEnd: nil,
            reservations: [],
            resvRule: nil,
            onlyView: true,
            targetDate: tomorrow,
            now: tomorrow,
            timeZone: shanghaiTZ
        )

        XCTAssertEqual(slots.count, 1)
        XCTAssertEqual(slots[0].status, .unavailable)
        XCTAssertEqual(slots[0].note, "暂不可约")
    }

    func testFlexibleTimestampDecodesMillisecondsAndStrings() throws {
        struct Wrapper: Decodable {
            let a: FlexibleICTimestamp
            let b: FlexibleICTimestamp
        }
        let json = #"{"a": 1796810400000, "b": "2026/12/09 14:00"}"#
        let decoded = try JSONDecoder().decode(Wrapper.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.a.date.timeIntervalSince1970, 1796810400, accuracy: 0.5)
        XCTAssertEqual(SZUDateFormatting.ymdString(from: decoded.b.date), "2026-12-09")
    }

    func testSessionCheckNeedsExplicitEvidenceOfExpiry() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let provider = LiveLibraryProvider(session: URLSession(configuration: config), tokenReader: { "fixture" },
            useOffCampusProxyResolver: { false }, cookieHeaderProvider: { _ in nil })
        let responses: [(Int, String, String, SessionAuthStatus?)] = [
            (503, "text/html", "<html>维护</html>", nil),
            (200, "text/html", "<html>请先连接校园网</html>", nil),
            (302, "text/plain", "", nil),
            (200, "application/json", #"{"code":0,"data":null}"#, nil),
            (200, "application/json", #"{"code":1005,"data":null}"#, nil),
            (401, "text/plain", "", .expired),
            (200, "application/json", #"{"code":300,"data":null}"#, .expired),
            (200, "application/json", #"{"code":0,"data":{"trueName":"示例","accNo":7}}"#, .signedIn(accountHint: "示例"))
        ]
        for (code, type, body, expected) in responses {
            StubURLProtocol.handler = { request in
                (HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil,
                                 headerFields: ["Content-Type": type])!, Data(body.utf8))
            }
            let result = await provider.verifySession()
            XCTAssertEqual(result, expected, "HTTP \(code), \(body)")
        }
        StubURLProtocol.handler = { _ in throw URLError(.timedOut) }
        let timedOut = await provider.verifySession()
        XCTAssertNil(timedOut)
        StubURLProtocol.handler = nil
    }

    func testLiveLibraryProviderThrowsAuthExpiredOnCode300() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)

        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path.contains("/roomMenu") {
                let body = #"{"code":0,"message":"查询成功","data":[{"id":1,"name":"粤海校区","children":[{"id":100570809,"name":"三楼静音舱（南馆）"}]}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }
            let body = #"{"code":300,"message":"用户未登录，请重新登录","data":null}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
        }

        let provider = LiveLibraryProvider(
            session: session,
            tokenReader: { nil },
            useOffCampusProxyResolver: { false },
            cookieHeaderProvider: { _ in nil }
        )

        do {
            _ = try await provider.fetchSchedule(campus: .yuehai, date: Date(), categoryId: nil)
            XCTFail("Expected ProviderError.authExpired on code 300")
        } catch let error as ProviderError {
            XCTAssertEqual(error.kind, .authExpired)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLiveLibraryProviderParsesLiveCabinsAndMyReservations() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)

        StubURLProtocol.handler = { request in
            let url = request.url!
            XCTAssertEqual(request.value(forHTTPHeaderField: "token"), "local-test-token")
            if url.path.contains("/roomMenu") {
                let body = #"{"code":0,"message":"查询成功","data":[{"id":1,"name":"粤海校区","children":[{"id":100570809,"name":"三楼静音舱（南馆）"}]}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }
            if url.path.contains("/reserve/resvInfo") {
                let body = """
                {
                  "code": 0,
                  "data": [
                    {
                      "uuid": "resv-1",
                      "resvBeginTime": "2026-12-10 14:00:00",
                      "resvEndTime": "2026-12-10 16:00:00",
                      "resvStatus": 2,
                      "resvDevInfoList": [{"devName": "南馆静音舱301", "labName": "三楼静音舱（南馆）"}]
                    }
                  ]
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }
            let body = """
            {
              "code": 0,
              "data": [
                {
                  "devId": 5001,
                  "devName": "南馆静音舱301",
                  "labId": 100570809,
                  "labName": "三楼静音舱（南馆）",
                  "openTimes": [{"openStartTime": "08:30", "openEndTime": "22:00"}],
                  "resvInfo": [
                    {"startTime": "2026-12-10 10:00:00", "endTime": "2026-12-10 12:00:00", "resvStatus": 2}
                  ]
                }
              ]
            }
            """
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
        }

        let provider = LiveLibraryProvider(
            session: session,
            now: { Date(timeIntervalSince1970: 1_796_832_000) }, // Before the fixture date, in any host timezone.
            tokenReader: { "local-test-token" },
            useOffCampusProxyResolver: { false },
            cookieHeaderProvider: { _ in nil }
        )

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghaiTZ
        let futureDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 10))!

        let snapshot = try await provider.fetchSchedule(campus: .yuehai, date: futureDate, categoryId: nil)
        XCTAssertFalse(snapshot.isMockData)
        XCTAssertEqual(snapshot.cabins.count, 1)
        XCTAssertEqual(snapshot.cabins[0].name, "南馆静音舱301")
        XCTAssertEqual(snapshot.cabins[0].availableCount, 2)

        let myItems = try await provider.fetchMyReservations()
        XCTAssertEqual(myItems.count, 1)
        XCTAssertFalse(myItems[0].isMockData)
        XCTAssertEqual(myItems[0].title, "南馆静音舱301")
        XCTAssertEqual(myItems[0].status, .upcoming)
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
