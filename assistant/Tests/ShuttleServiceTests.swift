import Foundation
import XCTest
@testable import SZUReservationAssistant

private final class ShuttleTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = ISO8601DateFormatter().date(from: "2026-12-12T16:00:10Z")!
    func now() -> Date { lock.withLock { time } }
    func advance(_ seconds: Double) { lock.withLock { time.addTimeInterval(seconds) } }
}

/// A closed, in-process fixture. The transport never contacts a school service or loads a session.
private actor ShuttleFixture {
    static let live = #"{"state":"ok","stale":false,"lastSuccessAt":"2026-12-12T16:00:09.123Z","unknown":23}"#
    static let stable = #"{"direction":"clockwise","routeId":"r:1","effectiveDate":"2026-12-13","confirmedAt":"2026-12-12T16:00:01Z"}"#
    static let forward = #"{"direction":"clockwise","moving":true,"observedAt":"2026-12-12T16:00:09Z","forward":false}"#
    static let assigned = #"{"direction":"counterclockwise","effectiveDate":"always"}"#
    private var directory = "/preview/initial/"
    private var stable = ShuttleFixture.stable
    private var motion = ShuttleFixture.forward
    private var assignment = ShuttleFixture.assigned
    private var status: String? = ShuttleFixture.live
    private var mock: String?
    private var expired = false
    private var mixed = false
    private var empty = false
    private(set) var paths = [String]()
    private(set) var onlyAnonymousGETs = true

    nonisolated func service(_ clock: ShuttleTestClock = ShuttleTestClock()) -> ShuttleService {
        ShuttleService(transport: { try await self.respond($0) }, now: { clock.now() })
    }

    func setDirection(_ stable: String, _ assignment: String, _ motion: String) {
        self.stable = stable
        self.assignment = assignment
        self.motion = motion
    }

    func setDirectory(_ value: String) { directory = value }
    func expirePreview() { expired = true }
    func setStatus(_ value: String?) { status = value }
    func setMock(_ endpoint: String) { mock = endpoint }
    func mixCampuses() { mixed = true }
    func hideVehicles() { empty = true }
    func count(_ suffix: String) -> Int { paths.filter { $0.hasSuffix(suffix) }.count }

    private func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        paths.append(url.path)
        onlyAnonymousGETs = onlyAnonymousGETs && request.httpMethod == "GET" && !request.httpShouldHandleCookies &&
            request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil &&
            url.scheme == "https" && url.host == "kpeak.szu.edu.cn" && url.port == 8443
        func result(_ code: Int, _ body: String, _ headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
            (Data(body.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!)
        }
        if url.path == "/" { return result(302, "", ["Location": directory]) }
        if expired && url.path.hasSuffix("/vehicles") {
            expired = false
            directory = "/preview/replaced/"
            return result(404, "")
        }
        let campus = url.path.contains("/lihu/") ? "lihu" : "yuehai"
        let body: String
        switch url.lastPathComponent {
        case "routes":
            body = #"[{"id":"r:1","campusId":"\#(campus)","name":"示例路线","polyline":[{"lat":22.5,"lng":113.9},{"lat":22.6,"lng":114}],"stopIds":["b","a"]}]"#
        case "stops":
            body = #"[{"id":"a","name":"示例甲","campusId":"yuehai","lat":22.5,"lng":113.9},{"id":"b","name":"示例乙","campusId":"yuehai","lat":22.6,"lng":114}]"#
        case "vehicles":
            if empty { return result(200, #"{"data":[],"mock":false}"#) }
            body = #"[{"id":"demo","name":"示例小巴","campusId":"\#(mixed ? "lihu" : campus)","routeId":"r:1","position":{"lat":22.5,"lng":113.9},"heading":133,"headingKnown":false,"updatedAt":"2026-12-12T16:00:10.000Z","status":"online","stableDirection":\#(stable),"directionAssignment":\#(assignment),"motion":\#(motion),"futureField":true}]"#
        case "source-status":
            guard let status else { throw URLError(.timedOut) }
            body = status
        default: throw URLError(.badURL)
        }
        return result(200, #"{"data":\#(body),"mock":\#(mock == url.lastPathComponent),"extra":42}"#)
    }
}

final class ShuttleServiceTests: XCTestCase {
    func testAnonymousReadOrdersStopsAndCachesOnlyStaticDataForFifteenMinutes() async throws {
        let fixture = ShuttleFixture()
        let clock = ShuttleTestClock()
        let service = fixture.service(clock)
        let snapshot = try await service.load(campus: "yuehai")
        XCTAssertEqual(snapshot.routes.first?.stops.map(\.id), ["b", "a"])
        XCTAssertTrue(snapshot.sourceOK)
        XCTAssertEqual(snapshot.fetchedAt, clock.now())
        let bus = try XCTUnwrap(snapshot.vehicles.first)
        XCTAssertEqual(bus.direction, "clockwise")
        XCTAssertEqual(bus.forward, false)
        XCTAssertTrue(bus.online)
        XCTAssertNil(bus.heading)
        clock.advance(899)
        let second = try await service.load(campus: "yuehai")
        XCTAssertFalse(second.sourceOK)
        let firstCount = await fixture.count("/stops")
        XCTAssertEqual(firstCount, 1)
        clock.advance(1)
        _ = try await service.load(campus: "yuehai")
        let anonymous = await fixture.onlyAnonymousGETs
        let paths = await fixture.paths
        XCTAssertTrue(anonymous)
        XCTAssertEqual(paths.filter { $0 == "/" }.count, 1)
        XCTAssertEqual(paths.filter { $0.hasSuffix("/routes") }.count, 2)
        XCTAssertEqual(paths.filter { $0.hasSuffix("/routes/r:1/stops") }.count, 2)
        XCTAssertEqual(paths.filter { $0.hasSuffix("/vehicles") }.count, 3)
        XCTAssertEqual(paths.filter { $0.hasSuffix("/source-status") }.count, 3)
    }

    func testDirectionUsesShanghaiTodayAndRejectsFreshOpposingMotion() async throws {
        let fixture = ShuttleFixture()
        let service = fixture.service()
        let yesterday = ShuttleFixture.stable.replacingOccurrences(of: "2026-12-13", with: "2026-12-12")
        let wrongRoute = ShuttleFixture.stable.replacingOccurrences(of: "r:1", with: "r:2")
        await fixture.setDirection(yesterday, ShuttleFixture.assigned, "null")
        let permanent = try await service.load(campus: "yuehai")
        XCTAssertEqual(permanent.vehicles.first?.direction, "counterclockwise")
        XCTAssertNil(permanent.vehicles.first?.forward)
        await fixture.setDirection(wrongRoute, ShuttleFixture.assigned, ShuttleFixture.forward)
        let conflicting = try await service.load(campus: "yuehai")
        XCTAssertNil(conflicting.vehicles.first?.direction)
        XCTAssertNil(conflicting.vehicles.first?.forward)
        XCTAssertEqual(conflicting.vehicles.first?.moving, true)
        await fixture.setDirection("null", "null", ShuttleFixture.forward)
        let fresh = try await service.load(campus: "yuehai")
        XCTAssertEqual(fresh.vehicles.first?.direction, "clockwise")
        await fixture.setDirection("null", "null", ShuttleFixture.forward.replacingOccurrences(of: "16:00:09", with: "15:57:00"))
        let old = try await service.load(campus: "yuehai")
        XCTAssertNil(old.vehicles.first?.direction)
        XCTAssertNil(old.vehicles.first?.forward)
    }

    func testMissingOrStaleStatusDoesNotTurnVehiclesIntoNoService() async throws {
        let fixture = ShuttleFixture()
        let service = fixture.service()
        let stale = ShuttleFixture.live.replacingOccurrences(of: "false", with: "true")
        let failed = ShuttleFixture.live.replacingOccurrences(of: "ok", with: "error")
        let old = ShuttleFixture.live.replacingOccurrences(of: "16:00:09.123", with: "15:59:39")
        for value in [stale, failed, old, nil] {
            await fixture.setStatus(value)
            let snapshot = try await service.load(campus: "yuehai")
            XCTAssertFalse(snapshot.sourceOK)
            XCTAssertEqual(snapshot.vehicles.count, 1)
        }
        await fixture.hideVehicles()
        await fixture.setStatus(ShuttleFixture.live)
        let empty = try await service.load(campus: "yuehai")
        XCTAssertTrue(empty.sourceOK)
        XCTAssertTrue(empty.vehicles.isEmpty)
        XCTAssertEqual(empty.routes.first?.stops.count, 2)
    }

    func testRejectsMockAndMismatchedCampus() async {
        for endpoint in ["vehicles", "source-status", "routes", "stops"] {
            let fixture = ShuttleFixture()
            await fixture.setMock(endpoint)
            do { _ = try await fixture.service().load(campus: "yuehai"); XCTFail("Accepted mock \(endpoint)") }
            catch ShuttleService.Failure.mock {}
            catch { XCTFail("Unexpected error \(error)") }
        }
        let fixture = ShuttleFixture()
        await fixture.mixCampuses()
        do { _ = try await fixture.service().load(campus: "yuehai"); XCTFail("Mixed vehicle list") }
        catch ShuttleService.Failure.campus {}
        catch { XCTFail("Unexpected error \(error)") }
        do { _ = try await fixture.service().load(campus: "lihu"); XCTFail("Mixed stop list") }
        catch ShuttleService.Failure.campus {}
        catch { XCTFail("Unexpected error \(error)") }
    }

    func testRejectsUnsafeRedirectsAndUnknownCampusBeforeFollowing() async {
        for value in ["https://other.example:8443/preview/demo/", "http://kpeak.szu.edu.cn:8443/preview/demo/",
                      "https://kpeak.szu.edu.cn/preview/demo/", "https://a@kpeak.szu.edu.cn:8443/preview/demo/",
                      "/preview/x%2Fy/", "/unexpected/", "/preview/key/?query=1"] {
            let fixture = ShuttleFixture()
            await fixture.setDirectory(value)
            do { _ = try await fixture.service().load(campus: "yuehai"); XCTFail("Accepted \(value)") }
            catch ShuttleService.Failure.endpoint {}
            catch { XCTFail("Unexpected error \(error)") }
            let paths = await fixture.paths
            XCTAssertEqual(paths, ["/"])
        }
        let fixture = ShuttleFixture()
        do { _ = try await fixture.service().load(campus: "other"); XCTFail("Unexpected campus") }
        catch ShuttleService.Failure.campus {}
        catch { XCTFail("Unexpected error \(error)") }
        let paths = await fixture.paths
        XCTAssertTrue(paths.isEmpty)
    }

    func testExpiredDirectoryRediscoveredOnFollowingLoad() async throws {
        let fixture = ShuttleFixture()
        let service = fixture.service()
        _ = try await service.load(campus: "yuehai")
        await fixture.expirePreview()
        do { _ = try await service.load(campus: "yuehai"); XCTFail("Stale directory was accepted") }
        catch ShuttleService.Failure.endpoint {}
        let snapshot = try await service.load(campus: "yuehai")
        XCTAssertTrue(snapshot.sourceOK)
        let paths = await fixture.paths
        XCTAssertEqual(paths.filter { $0 == "/" }.count, 2)
        XCTAssertTrue(paths.contains("/preview/replaced/api/campuses/yuehai/routes"))
    }
}
