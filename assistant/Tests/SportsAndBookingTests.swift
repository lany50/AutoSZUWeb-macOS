import XCTest
@testable import SZUReservationAssistant

final class SportsAndBookingTests: XCTestCase {
    func testParseSportsFundingBalanceFromEMAPResponse() throws {
        let json = """
        {
          "code": "0",
          "datas": {
            "getSelfMoney": {
              "rows": [
                {"ZJE": 168.5}
              ]
            }
          }
        }
        """
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(LiveSportsProvider.parseRefundBalance(from: obj), "168.50")
    }

    func testLiveSportsProviderFetchesBalanceSlotsAndSubmitsBooking() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SportsStubURLProtocol.self]
        let session = URLSession(configuration: config)

        let capturedSubmitBody = LockedBox<String?>(nil)

        SportsStubURLProtocol.handler = { request in
            let url = request.url!
            let path = url.path

            if path.hasSuffix("getSportVenueData.do") {
                let body = """
                {
                  "code": "0",
                  "campusList": [{"XQDM": "1", "XQDM_DISPLAY": "粤海校区"}],
                  "xmList": [{"XMDM": "001", "XMMC": "羽毛球", "XQDM": "1", "DCFS": "1.0"}],
                  "packageVenueList": [{"WID": "v1", "CGBM": "CG01", "CGMC": "元平体育馆", "SSXQ": "1", "XM": "001"}]
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }

            if path.hasSuffix("getRqList.do") {
                let body = #"["2026-12-09", "2026-12-10"]"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }

            if path.hasSuffix("getSelfMoney.do") {
                let body = #"{"code":"0","datas":{"getSelfMoney":{"rows":[{"ZJE":"215.00"}]}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }

            if path.hasSuffix("getTimeList.do") {
                let body = #"[{"CODE":"19:00-20:00","disabled":false},{"CODE":"20:00-21:00","disabled":true}]"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }

            if path.hasSuffix("getOpeningRoom.do") {
                let body = """
                {
                  "code": "0",
                  "datas": {
                    "getOpeningRoom": {
                      "rows": [
                        {
                          "WID": "cd-wid-10",
                          "CQBM": "CQ01",
                          "CGBM": "CG01",
                          "CGMC": "元平体育馆",
                          "CDMC": "10号场",
                          "XMDM": "001",
                          "XQDM": "1",
                          "DJ": 30,
                          "disabled": false
                        },
                        {
                          "WID": "cd-wid-3",
                          "CQBM": "CQ01",
                          "CGBM": "CG01",
                          "CGMC": "元平体育馆",
                          "CDMC": "3号场",
                          "XMDM": "001",
                          "XQDM": "1",
                          "DJ": 30,
                          "disabled": false
                        }
                      ]
                    }
                  }
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }

            if path.hasSuffix("insertVenueBookingInfo.do") {
                if let bodyData = request.httpBody ?? request.httpBodyStream.flatMap(Self.readStream) {
                    capturedSubmitBody.set(String(data: bodyData, encoding: .utf8))
                }
                let body = #"{"code":"0","msg":"预约成功"}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }

            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let provider = LiveSportsProvider(
            session: session,
            identityReader: { SportsUserIdentity(userId: "fixture_student", userName: "测试同学") },
            cookieHeaderProvider: { _ in "JSESSIONID=test" }
        )

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let targetDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 9))!

        let snapshot = try await provider.fetchSchedule(
            campus: .yuehai,
            date: targetDate,
            sportType: "羽毛球",
            bookingMode: .package
        )

        let outOfHorizon = cal.date(from: DateComponents(year: 2026, month: 12, day: 15))!
        let corrected = try await provider.fetchSchedule(campus: .yuehai, date: outOfHorizon, sportType: "羽毛球",
                                                        bookingMode: .dismissal, selectedTimeRange: "20:00-21:00")
        XCTAssertEqual(SZUDateFormatting.ymdString(from: corrected.date), "2026-12-09")
        XCTAssertEqual(corrected.effectiveMode, .package)
        XCTAssertEqual(corrected.selectedTimeRange, "19:00-20:00")
        XCTAssertTrue(corrected.slots.allSatisfy { $0.dateText == "2026-12-09" && $0.bookingMode == .package })

        XCTAssertFalse(snapshot.isMockData)
        XCTAssertEqual(snapshot.refundBalanceText, "215.00")
        XCTAssertEqual(snapshot.sportTypes, ["羽毛球"])
        XCTAssertEqual(snapshot.timeSlots.count, 2)
        XCTAssertEqual(snapshot.selectedTimeRange, "19:00-20:00")
        // Verify natural numeric sort puts 3号场 before 10号场
        XCTAssertEqual(snapshot.slots.map(\.courtNumber), ["3号场", "10号场"])

        let availableSlot = try XCTUnwrap(snapshot.slots.first(where: { $0.status == .available }))
        XCTAssertEqual(availableSlot.venueName, "元平体育馆")
        XCTAssertEqual(availableSlot.courtNumber, "3号场")
        XCTAssertEqual(availableSlot.priceText, "¥30")
        XCTAssertTrue(availableSlot.canDirectBook)

        let submitRes = try await provider.submitReservation(slot: availableSlot)
        XCTAssertTrue(submitRes.requiresPayment)
        let bodyText = try XCTUnwrap(capturedSubmitBody.get())
        XCTAssertTrue(bodyText.contains("CDWID=cd-wid-3"))
        XCTAssertTrue(bodyText.contains("YYRGH=fixture_student"))
        XCTAssertTrue(bodyText.contains("PC_OR_PHONE=pc"))
    }

    func testLiveSportsProviderDetectsCASRedirectAsAuthExpired() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SportsStubURLProtocol.self]
        let session = URLSession(configuration: config)

        SportsStubURLProtocol.handler = { _ in
            let casURL = URL(string: "https://authserver.szu.edu.cn/authserver/login")!
            let resp = HTTPURLResponse(url: casURL, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html;charset=UTF-8"])!
            return (resp, Data("<html>统一身份认证</html>".utf8))
        }

        let provider = LiveSportsProvider(
            session: session,
            identityReader: { nil },
            cookieHeaderProvider: { _ in nil }
        )

        do {
            _ = try await provider.fetchSchedule(campus: .yuehai, date: Date())
            XCTFail("Expected authExpired on CAS HTML response")
        } catch let error as ProviderError {
            XCTAssertEqual(error.kind, .authExpired)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLibraryDirectSubmitSendsVerifiedJSONPayload() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SportsStubURLProtocol.self]
        let session = URLSession(configuration: config)

        let capturedJSON = LockedBox<[String: Any]?>(nil)

        SportsStubURLProtocol.handler = { request in
            let url = request.url!
            if request.httpMethod == "POST", url.path.hasSuffix("/ic-web/reserve") {
                if let bodyData = request.httpBody ?? request.httpBodyStream.flatMap(Self.readStream),
                   let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                    capturedJSON.set(obj)
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(#"{"code":0,"message":"新增成功","data":null}"#.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let provider = LiveLibraryProvider(
            session: session,
            tokenReader: { "tok-123" },
            accNoReader: { 7 },
            useOffCampusProxyResolver: { false },
            cookieHeaderProvider: { _ in nil }
        )

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let targetDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 10))!

        let result = try await provider.submitReservation(
            LibraryBookingRequest(
                devId: 5001,
                cabinName: "南馆三楼静音舱 S301",
                floor: "南馆 3F",
                date: targetDate,
                startTime: "14:00",
                endTime: "16:00"
            )
        )
        XCTAssertTrue(result.message.contains("新增成功"))

        let payload = try XCTUnwrap(capturedJSON.get())
        XCTAssertEqual(payload["sysKind"] as? Int, 1)
        XCTAssertEqual(payload["appAccNo"] as? Int, 7)
        XCTAssertEqual(payload["resvDev"] as? [Int], [5001])
        XCTAssertEqual(payload["resvMember"] as? [Int], [7])
        XCTAssertEqual(payload["resvBeginTime"] as? String, "2026-12-10 14:00:00")
        XCTAssertEqual(payload["resvEndTime"] as? String, "2026-12-10 16:00:00")
    }

    func testLostPostResponseFromBothSchoolsIsIndeterminateButLocalValidationIsDefinite() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SportsStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        SportsStubURLProtocol.handler = { _ in throw URLError(.timedOut) }
        let sports = LiveSportsProvider(session: session,
            identityReader: { SportsUserIdentity(userId: "fixture", userName: "") }, cookieHeaderProvider: { _ in nil })
        let slot = SportsVenueSlot(id: "fixture", campus: .yuehai, sportType: "羽毛球", venueName: "测试馆", courtNumber: "1",
            bookingMode: .package, dateText: "2099-01-01", timeRange: "14:00-15:00", status: .available, priceText: nil, courtWID: "court")
        do { _ = try await sports.submitReservation(slot: slot); XCTFail("Lost response must be checked") }
        catch BookingReceiptError.missing {}
        let library = LiveLibraryProvider(session: session, tokenReader: { "fixture" }, accNoReader: { 123 },
            useOffCampusProxyResolver: { false }, cookieHeaderProvider: { _ in nil })
        let req = LibraryBookingRequest(devId: 7, cabinName: "测试舱", floor: "1", date: Date(), startTime: "14:00", endTime: "15:00")
        do { _ = try await library.submitReservation(req); XCTFail("Lost response must be checked") }
        catch BookingReceiptError.missing {}
        let noAccount = LiveLibraryProvider(session: session, tokenReader: { nil }, accNoReader: { nil },
            useOffCampusProxyResolver: { false }, cookieHeaderProvider: { _ in nil })
        do { _ = try await noAccount.submitReservation(req); XCTFail("Local preflight must fail") }
        catch is ProviderError {} // the actual booking request was never sent

        SportsStubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            return (HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil,
                headerFields: ["Content-Type": "text/html"])!, Data("<html>Maintenance</html>".utf8))
        }
        do { _ = try await sports.submitReservation(slot: slot); XCTFail("An HTML 503 cannot prove rejection") }
        catch BookingReceiptError.missing {}
        do { _ = try await library.submitReservation(req); XCTFail("An HTML 503 cannot prove rejection") }
        catch BookingReceiptError.missing {}

        SportsStubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!, Data(#"{"msg":"缺少业务返回码"}"#.utf8))
        }
        do { _ = try await sports.submitReservation(slot: slot); XCTFail("Missing receipt code is indeterminate") }
        catch BookingReceiptError.missing {}
    }

    func testExactCourtAndTimeCannotConfirmSchoolOrderForDifferentOrMissingAccount() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SportsStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let day = "2099-01-01", time = "14:00-15:00"
        SportsStubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let owners = ["other", "", "fixture"]
            let data: Data
            if url.path.hasSuffix("myBookingInfo.do") {
                let rows: [[String: String]] = owners.enumerated().map { index, owner in
                    var row = ["WID": "order-\(index)", "CDWID": "7", "SFZF": "0", "VERIFY_TYPE": "YY_WZF",
                               "CDMC": "1号场", "YYRQ": day, "KYYSJD": time]
                    if !owner.isEmpty { row["YYRGH"] = owner }
                    return row
                }
                data = try JSONSerialization.data(withJSONObject: ["datas": ["myBookingInfo": ["rows": rows]]])
            } else {
                let rows: [[String: Any]] = owners.enumerated().map { index, owner in
                    var row: [String: Any] = ["uuid": "order-\(index)", "resvStatus": 2,
                        "resvBeginTime": "\(day) 14:00:00", "resvEndTime": "\(day) 15:00:00",
                        "resvDevInfoList": [["devId": "7", "devName": "1号舱"]]]
                    if !owner.isEmpty { row["appAccNo"] = owner == "fixture" ? "123" : "456" }
                    return row
                }
                data = try JSONSerialization.data(withJSONObject: ["code": 0, "data": rows])
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, data)
        }
        let sports = LiveSportsProvider(session: session,
            identityReader: { SportsUserIdentity(userId: "fixture", userName: "") }, cookieHeaderProvider: { _ in nil })
        let library = LiveLibraryProvider(session: session, tokenReader: { "fixture" }, accNoReader: { 123 },
            useOffCampusProxyResolver: { false }, cookieHeaderProvider: { _ in nil })
        for (system, rows) in [(ReservationSystemKind.sports, try await sports.fetchMyReservations()),
                               (.library, try await library.fetchMyReservations())] {
            let reportDay = try XCTUnwrap(rows.first?.dateText)
            let key = BookingReceiptKey(owner: "opaque-local-owner", system: system, resource: "7", date: reportDay, time: time)
            XCTAssertEqual(rows.count, 3, "Normal history remains usable even when ownership cannot confirm this submission")
            XCTAssertEqual(rows.filter(key.matches).map(\.id), ["order-2"])
        }
    }

    func testLibraryTimePickerCapsAtThreeHoursAndDefaultsToTwoHours() {
        let slot = LibraryTimeSlot(id: "s1", startTime: "10:00", endTime: "16:00", status: .available)
        let ends = LibraryTimePickerHelper.endOptions(for: "10:00", in: slot)
        XCTAssertEqual(ends.first, "10:30")
        XCTAssertEqual(ends.last, "13:00")
        XCTAssertEqual(LibraryTimePickerHelper.defaultEnd(for: "10:00", in: slot), "12:00")
    }

    func testNotificationStartDateParserAndCapacityInference() {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let parsed = NotificationManager.parseStartDate(dateText: "2026-12-09", timeRange: "14:00-16:00", timeZone: tz)
        XCTAssertNotNil(parsed)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: parsed!)
        XCTAssertEqual(comps.year, 2026)
        XCTAssertEqual(comps.month, 12)
        XCTAssertEqual(comps.day, 9)
        XCTAssertEqual(comps.hour, 14)
        XCTAssertEqual(comps.minute, 0)

        XCTAssertEqual(LibraryCapacityGroup.infer(minUser: 1, maxUser: 1, name: "S301", kindName: nil), .single)
        XCTAssertEqual(LibraryCapacityGroup.infer(minUser: 1, maxUser: 2, name: "S302", kindName: nil), .double)
        XCTAssertEqual(LibraryCapacityGroup.infer(minUser: 2, maxUser: 4, name: "D401", kindName: nil), .quad)
        XCTAssertEqual(LibraryCapacityGroup.infer(minUser: 3, maxUser: 8, name: "D403", kindName: nil), .group)
    }

    private static func readStream(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()

    init(_ value: T) { self.value = value }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class SportsStubURLProtocol: URLProtocol, @unchecked Sendable {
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
