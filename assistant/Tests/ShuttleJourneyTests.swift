import XCTest
@testable import SZUReservationAssistant

/// Synthetic metre grid close to the equator. Four corners form a 400 × 300 m
/// loop with an extra boarding stop 160 m along the southern edge.
final class ShuttleJourneyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func point(_ x: Double, _ y: Double) -> ShuttlePoint {
        ShuttlePoint(lat: y * 0.000009, lng: x * 0.000009)
    }

    private func stop(_ name: String, _ x: Double, _ y: Double) -> ShuttleStop {
        ShuttleStop(id: name, name: name, point: point(x, y))
    }

    private var a: ShuttleStop { stop("A", 0, 0) }
    private var b: ShuttleStop { stop("B", 400, 0) }
    private var c: ShuttleStop { stop("C", 400, 300) }
    private var d: ShuttleStop { stop("D", 0, 300) }
    private var e: ShuttleStop { stop("E", 160, 0) }
    private var loop: [ShuttlePoint] { [a.point, b.point, c.point, d.point, a.point] }

    private func circuit(_ line: [ShuttlePoint]? = nil, stops: [ShuttleStop]? = nil) -> ShuttleCircuit? {
        // The stops are intentionally not supplied in route order.
        ShuttleCircuit(ShuttleRoute(id: "loop", name: "矩形", polyline: line ?? loop, stops: stops ?? [c, a, d, e, b]))
    }

    private func bus(_ x: Double, _ y: Double, id: String = "bus", route: String = "loop",
                     direction: ShuttleDirection? = .counterclockwise, forward: Bool? = nil,
                     moving: Bool? = nil, online: Bool = true, time: TimeInterval = 0) -> ShuttleVehicle {
        ShuttleVehicle(id: id, name: id, routeID: route, position: point(x, y), updatedAt: now.addingTimeInterval(time),
                       direction: direction?.rawValue, forward: forward, moving: moving, heading: nil, online: online)
    }

    func testReversingPublishedGeometryPreservesPhysicalDirectionAndDistance() throws {
        let normal = try XCTUnwrap(circuit())
        let reversed = try XCTUnwrap(circuit(Array(loop.reversed())))
        XCTAssertEqual(normal.forward, .counterclockwise)
        XCTAssertEqual(reversed.forward, .clockwise)
        XCTAssertEqual(normal.length, 1400, accuracy: 2)
        for route in [normal, reversed] {
            XCTAssertEqual(route.shortest(from: a, to: e), .counterclockwise)
            XCTAssertEqual(route.shortest(from: e, to: a), .clockwise)
            let vehicle = bus(100, 0, forward: route.forward == .counterclockwise)
            let result = try XCTUnwrap(route.approach(vehicle, boarding: b, direction: .counterclockwise, now: now))
            XCTAssertEqual(result.distance, 300, accuracy: 1)
        }
    }

    func testRideOrdersStopsByTravelAndWrapsAtLastVertex() throws {
        let route = try XCTUnwrap(circuit())
        XCTAssertEqual(route.ride(from: d, to: b, direction: .counterclockwise).map(\.id), ["A", "E", "B"])
        XCTAssertEqual(route.ride(from: b, to: d, direction: .clockwise).map(\.id), ["E", "A", "D"])
        XCTAssertEqual(route.ride(from: d, to: b, direction: .clockwise).map(\.id), ["C", "B"])
        XCTAssertTrue(route.ride(from: e, to: e, direction: .clockwise).isEmpty)
        XCTAssertTrue(route.ride(from: a, to: stop("unknown", 160, 0), direction: .clockwise).isEmpty)
    }

    func testApproachAcrossSeamUsesRoadLengthAndDistancesToBoarding() throws {
        let route = try XCTUnwrap(circuit())
        let normal = try XCTUnwrap(route.approach(bus(0, 250), boarding: b, direction: .counterclockwise, now: now))
        XCTAssertEqual(normal.distance, 650, accuracy: 1)
        XCTAssertEqual(normal.next, "A")
        XCTAssertEqual(normal.passing.map(\.name), ["A", "E"])
        XCTAssertEqual(try XCTUnwrap(normal.passing.first).meters, 400, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(normal.passing.last).meters, 240, accuracy: 1)
        let reverse = bus(110, 0, direction: .clockwise, forward: false)
        let result = try XCTUnwrap(route.approach(reverse, boarding: d, direction: .clockwise, now: now))
        XCTAssertEqual(result.distance, 410, accuracy: 1)
        XCTAssertEqual(result.passing.map(\.name), ["A"])
    }

    func testBusJustPastStopAndBusAlreadyLeavingAreDifferent() throws {
        let route = try XCTUnwrap(circuit())
        for x in [130.0, 160, 190] {
            let nearby = try XCTUnwrap(route.approach(bus(x, 0), boarding: e, direction: .counterclockwise, now: now))
            XCTAssertTrue(nearby.atStop)
            XCTAssertEqual(nearby.distance, 0)
            XCTAssertTrue(nearby.passing.isEmpty)
        }
        let leaving = try XCTUnwrap(route.approach(bus(240, 0), boarding: e, direction: .counterclockwise, now: now))
        XCTAssertFalse(leaving.atStop)
        XCTAssertEqual(leaving.distance, 1320, accuracy: 2)
        // A projection at the stop is insufficient if the physical fix is well away.
        let offset = route.approach(bus(130, -48), boarding: e, direction: .counterclockwise, now: now)
        XCTAssertNotEqual(offset?.atStop, true)
    }

    func testExcludesWrongRouteDirectionOfflineAndStaleOrFutureFixes() throws {
        let route = try XCTUnwrap(circuit())
        for vehicle in [
            bus(100, 0, route: "other"), bus(100, 0, direction: nil),
            bus(100, 0, direction: .clockwise), bus(100, 0, forward: false),
            bus(100, 0, online: false), bus(100, 0, time: -31), bus(100, 0, time: 6)
        ] {
            XCTAssertNil(route.approach(vehicle, boarding: b, direction: .counterclockwise, now: now))
        }
        for stamp in [-30.0, 5] {
            XCTAssertNotNil(route.approach(bus(100, 0, time: stamp), boarding: b, direction: .counterclockwise, now: now))
        }
    }

    func testOffRouteAndAmbiguousHairpinFixesAreExcluded() throws {
        let route = try XCTUnwrap(circuit())
        XCTAssertNotNil(route.approach(bus(200, -59), boarding: b, direction: .counterclockwise, now: now))
        XCTAssertNil(route.approach(bus(200, -61), boarding: b, direction: .counterclockwise, now: now))
        let hairpin = try XCTUnwrap(circuit([a.point, b.point, point(400, 12), point(0, 12), a.point],
                                            stops: [a, b, stop("middle", 200, 6), stop("far", 200, 130)]))
        XCTAssertEqual(hairpin.stops.map(\.id), ["A", "B"])
        XCTAssertNil(hairpin.approach(bus(200, 6), boarding: b, direction: .counterclockwise, now: now))
        XCTAssertNotNil(hairpin.approach(bus(200, 0), boarding: b, direction: .counterclockwise, now: now))
    }

    func testRepeatedVerticesAreHarmlessButInvalidCircuitsAreRejected() throws {
        let repeated = try XCTUnwrap(circuit(loop.flatMap { [$0, $0] }))
        XCTAssertEqual(repeated.length, 1400, accuracy: 2)
        let result = try XCTUnwrap(repeated.approach(bus(100, 0), boarding: e, direction: .counterclockwise, now: now))
        XCTAssertEqual(result.distance, 60, accuracy: 1)
        XCTAssertNil(circuit(Array(loop.dropLast())))
        XCTAssertNil(circuit([a.point, b.point, e.point, a.point]))
        XCTAssertNil(circuit(Array(repeating: a.point, count: 6)))
        XCTAssertNil(circuit(stops: [a, b, a]))
        XCTAssertNil(circuit(stops: [a, stop("outside", 500, 500)]))
    }

    // Watch tests use exact distances so notification boundaries do not depend
    // on the geographic projection or the device clock.
    private func fix(_ meters: Double, at time: TimeInterval, id: String = "bus", moving: Bool? = nil,
                     online: Bool = true, atStop: Bool = false) -> ShuttleCandidate {
        ShuttleCandidate(vehicle: bus(400 - meters, 0, id: id, moving: moving, online: online, time: time),
                         distance: meters, next: "B", passing: [], atStop: atStop)
    }

    func testMovingBusThresholdIsInclusiveAndDoesNotAlertAtStop() {
        var watch = ShuttleWatch(now: now, threshold: 200)
        let candidates = [fix(201, at: 0, id: "outside", moving: true), fix(45, at: 0, id: "at-edge", moving: true),
                          fix(0, at: 0, id: "arrived", moving: true, atStop: true)]
        XCTAssertNil(watch.match(candidates, now: now))
        XCTAssertEqual(watch.match([fix(200, at: 0, moving: true)], now: now)?.id, "bus")
    }

    func testStationaryDriftDuplicateAndReversingFixesCannotAlert() {
        var watch = ShuttleWatch(now: now, threshold: 200)
        XCTAssertNil(watch.match([fix(185, at: 0, moving: false)], now: now))
        XCTAssertNil(watch.match([fix(178, at: 4, moving: false)], now: now.addingTimeInterval(4)))
        XCTAssertNil(watch.match([fix(140, at: 4, moving: true)], now: now.addingTimeInterval(5)))
        XCTAssertNil(watch.match([fix(110, at: 3, moving: true)], now: now.addingTimeInterval(6)))
        XCTAssertNil(watch.match([fix(188, at: 8, moving: true)], now: now.addingTimeInterval(8)))
        XCTAssertNil(watch.match([fix(188, at: 12)], now: now.addingTimeInterval(12)))
    }

    func testTwoReliableFixesCanConfirmApproachWithoutMotionFlag() {
        var watch = ShuttleWatch(now: now, threshold: 200)
        XCTAssertNil(watch.match([fix(211, at: 0)], now: now))
        let arrival = fix(180, at: 5)
        XCTAssertEqual(watch.match([arrival], now: now.addingTimeInterval(5))?.distance, 180)
        XCTAssertNil(watch.match([arrival], now: now.addingTimeInterval(6)))
    }

    func testSignalGapImpossibleJumpExpiredWatchAndStaleFixesCannotAlert() {
        var watch = ShuttleWatch(now: now, threshold: 200)
        XCTAssertNil(watch.match([fix(290, at: 0)], now: now))
        XCTAssertNil(watch.match([fix(110, at: 1, moving: true)], now: now.addingTimeInterval(1)))
        XCTAssertNil(watch.match([fix(92, at: 50)], now: now.addingTimeInterval(50)))
        XCTAssertNil(watch.match([fix(80, at: 55, online: false)], now: now.addingTimeInterval(55)))
        XCTAssertNil(watch.match([fix(65, at: 60, moving: true)], now: now.addingTimeInterval(91)))
        XCTAssertNil(watch.match([fix(60, at: 100, moving: true)], now: now.addingTimeInterval(92)))
        XCTAssertNil(watch.match([fix(90, at: 1800, moving: true)], now: now.addingTimeInterval(1800)))
    }

    func testWatchTracksVehiclesIndependentlyAndChoosesNearestEligibleBus() {
        var watch = ShuttleWatch(now: now, threshold: 200)
        XCTAssertNil(watch.match([fix(190, at: 0, id: "far"), fix(140, at: 0, id: "near")], now: now))
        let candidates = [fix(170, at: 5, id: "far"), fix(123, at: 5, id: "near"),
                          fix(85, at: 5, id: "new"), fix(70, at: 5, id: "offline", moving: true, online: false)]
        XCTAssertEqual(watch.match(candidates, now: now.addingTimeInterval(5))?.id, "near")
    }
}
