import XCTest
@testable import SZUReservationAssistant

@MainActor
final class ShuttleStoreTests: XCTestCase {
    private func store() -> ShuttleStore {
        let name = "shuttle.tests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let value = ShuttleStore(defaults: defaults)
        value.preview()
        return value
    }

    private func approaching(_ store: ShuttleStore, healthy: Bool = true,
                             direction: String = "clockwise", age: TimeInterval = 0) throws -> ShuttleSnapshot {
        let route = try XCTUnwrap(store.circuit?.route)
        let vehicle = ShuttleVehicle(id: "approach", name: "模拟车", routeID: route.id,
            position: route.stops[route.stops.count - 2].point, updatedAt: Date().addingTimeInterval(-age),
            direction: direction, forward: nil, moving: true, heading: nil, online: true)
        return ShuttleSnapshot(routes: [route], vehicles: [vehicle], sourceOK: healthy, fetchedAt: Date())
    }

    func testWaitContinuesAfterCloseAndCompletesOnlyOnce() throws {
        let model = store()
        XCTAssertTrue(model.waiting)
        model.setVisible(true)
        model.setVisible(false)
        XCTAssertTrue(model.waiting)
        XCTAssertNotNil(model.chip)
        let snapshot = try approaching(model)
        model.receive(snapshot)
        let message = try XCTUnwrap(model.alert)
        XCTAssertTrue(message.contains("模拟车"))
        XCTAssertFalse(model.waiting)
        let stamp = try XCTUnwrap(model.alertTime)
        model.receive(snapshot)
        XCTAssertEqual(model.alertTime, stamp)
        XCTAssertEqual(model.alert, message)
    }

    func testInvalidSignalsDoNotNotifyOrEndWaiting() throws {
        let model = store()
        for sample in [try approaching(model, healthy: false),
                       try approaching(model, direction: "counterclockwise"),
                       try approaching(model, age: 31)] {
            model.receive(sample)
            XCTAssertTrue(model.waiting)
            XCTAssertTrue(model.candidates.isEmpty)
            XCTAssertNil(model.alert)
        }
        model.receive(try approaching(model))
        XCTAssertFalse(model.waiting)
        XCTAssertNotNil(model.alert)
    }

    func testStoppingAndSwitchingCampusDiscardPreviousWait() throws {
        let model = store()
        let arrival = try approaching(model)
        model.stop()
        model.receive(arrival)
        XCTAssertNil(model.chip)
        XCTAssertNil(model.alert)
        XCTAssertFalse(model.waiting)
        model.selectCampus(.lihu)
        XCTAssertNil(model.circuit)
        XCTAssertNil(model.snapshot)
        XCTAssertTrue(model.candidates.isEmpty)
        model.selectCampus(.yuehai)
        XCTAssertEqual(model.originName, "湖畔广场")
        XCTAssertEqual(model.destinationName, "星光书院")
        XCTAssertNil(model.watch)
    }

    func testDirectionAndBoardingPersistButWaitNeverRestarts() {
        let name = "shuttle.settings.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = ShuttleStore(defaults: defaults)
        model.preview()
        model.chooseThreshold(300)
        XCTAssertEqual(model.threshold, 600)
        model.stop()
        model.chooseThreshold(800)
        model.select(from: "湖畔广场", to: "星光书院")
        XCTAssertEqual(model.direction, .clockwise)
        XCTAssertEqual(model.trip.first?.name, "西南宿舍区")
        model.select(from: "星光书院", to: "湖畔广场")
        let restored = ShuttleStore(defaults: defaults)
        XCTAssertEqual(restored.direction, .counterclockwise)
        XCTAssertEqual(restored.originName, "星光书院")
        XCTAssertEqual(restored.destinationName, "湖畔广场")
        XCTAssertEqual(restored.threshold, 800)
        XCTAssertFalse(restored.waiting)
    }
}
