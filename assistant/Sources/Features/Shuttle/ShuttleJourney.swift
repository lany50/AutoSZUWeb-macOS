import Foundation

enum ShuttleDirection: String, CaseIterable, Sendable {
    case clockwise, counterclockwise
    var name: String { self == .clockwise ? "顺时针" : "逆时针" }
    var reverse: Self { self == .clockwise ? .counterclockwise : .clockwise }
}

struct ShuttleCandidate: Identifiable, Sendable {
    var id: String { vehicle.id }
    let vehicle: ShuttleVehicle
    let distance: Double
    let next: String?
    let passing: [(name: String, meters: Double)]
    let atStop: Bool

    var distanceText: String { atStop ? "已在站旁" : Self.format(distance) }

    static func format(_ meters: Double) -> String {
        meters >= 1000 ? String(format: "%.1f 公里", meters / 1000) : "\(max(1, Int(meters.rounded()))) 米"
    }
}

/// Use the direction of the published polyline and distances along it.
/// A bus on the other side of a loop can be near the stop in a straight line.
struct ShuttleCircuit: Sendable {
    private struct Vector: Sendable {
        let x, y: Double
        init(_ p: ShuttlePoint, relativeTo origin: ShuttlePoint) {
            x = (p.lng - origin.lng) * 111195 * cos(origin.lat * .pi / 180)
            y = (p.lat - origin.lat) * 111195
        }
        func distance(_ b: Vector) -> Double { hypot(x - b.x, y - b.y) }
    }

    private struct Segment: Sendable {
        let a: Vector
        let dx, dy, length, start: Double
        func snap(_ point: Vector) -> (along: Double, error: Double) {
            let x = point.x - a.x, y = point.y - a.y
            let t = min(1, max(0, (x * dx + y * dy) / (length * length)))
            return (start + t * length, hypot(x - t * dx, y - t * dy))
        }
    }
    let route: ShuttleRoute
    let length: Double
    let forward: ShuttleDirection
    private let origin: ShuttlePoint
    private let segments: [Segment]
    private let offsets: [String: Double]

    init?(_ route: ShuttleRoute) {
        guard let origin = route.polyline.first, route.polyline.count >= 4,
              route.stops.count >= 2, Set(route.stops.map(\.id)).count == route.stops.count else { return nil }
        let points = route.polyline.map { Vector($0, relativeTo: origin) }
        guard let first = points.first, let last = points.last, first.distance(last) < 30 else { return nil }
        var area = 0.0, length = 0.0, segments = [Segment]()
        for (a, b) in zip(points, points.dropFirst() + [first]) {
            let size = a.distance(b)
            guard size.isFinite else { return nil }
            if size < 0.1 { continue }
            segments.append(Segment(a: a, dx: b.x - a.x, dy: b.y - a.y, length: size, start: length))
            area += a.x * b.y - b.x * a.y
            length += size
        }
        guard length > 100, length < 50000, abs(area) > 100 else { return nil }
        self.origin = origin
        self.segments = segments
        self.length = length
        self.forward = area < 0 ? .clockwise : .counterclockwise
        self.route = route
        var offsets: [String: Double] = [:]
        for stop in route.stops {
            let p = Vector(stop.point, relativeTo: origin)
            let matches = segments.map { $0.snap(p) }
            guard let best = matches.min(by: { $0.error < $1.error }), best.error <= 60 else { continue }
            // A stop on both branches of a hairpin has no unique boarding side.
            if matches.contains(where: {
                let difference = abs($0.along - best.along)
                return min(difference, length - difference) > 120 && $0.error < best.error + 5
            }) { continue }
            offsets[stop.id] = best.along
        }
        guard offsets.count >= 2 else { return nil }
        self.offsets = offsets
    }

    var stops: [ShuttleStop] { route.stops.filter { offsets[$0.id] != nil } }

    private func gap(_ start: Double, _ end: Double, _ direction: ShuttleDirection) -> Double {
        let delta = direction == forward ? end - start : start - end
        return (delta + length).truncatingRemainder(dividingBy: length)
    }

    func ride(from start: ShuttleStop, to end: ShuttleStop, direction: ShuttleDirection) -> [ShuttleStop] {
        guard let a = offsets[start.id], let b = offsets[end.id], start.id != end.id else { return [] }
        let trip = gap(a, b, direction)
        return route.stops.compactMap { stop -> (ShuttleStop, Double)? in
            guard let offset = offsets[stop.id] else { return nil }
            let d = gap(a, offset, direction)
            return d > 0 && d <= trip ? (stop, d) : nil
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    func shortest(from start: ShuttleStop, to end: ShuttleStop) -> ShuttleDirection {
        guard let a = offsets[start.id], let b = offsets[end.id] else { return forward }
        return gap(a, b, forward) <= length / 2 ? forward : forward.reverse
    }

    func approach(_ vehicle: ShuttleVehicle, boarding: ShuttleStop, direction: ShuttleDirection,
                  now: Date) -> ShuttleCandidate? {
        guard vehicle.routeID == route.id, vehicle.online, vehicle.direction == direction.rawValue,
              (-5...30).contains(now.timeIntervalSince(vehicle.updatedAt)),
              let target = offsets[boarding.id] else { return nil }
        if let advancing = vehicle.forward, advancing != (forward == direction) { return nil }
        let position = Vector(vehicle.position, relativeTo: origin)
        let matches = segments.map { $0.snap(position) }
        guard let best = matches.min(by: { $0.error < $1.error }), best.error <= 60 else { return nil }
        if matches.contains(where: {
            let difference = abs($0.along - best.along)
            return min(difference, length - difference) > 120 && $0.error < best.error + 8
        }) { return nil }
        let ahead = gap(best.along, target, direction)
        let atStop = min(ahead, length - ahead) <= 45
        if atStop && position.distance(Vector(boarding.point, relativeTo: origin)) > 50 { return nil }
        let upcoming = route.stops.compactMap { stop -> (name: String, delta: Double)? in
            guard let offset = offsets[stop.id] else { return nil }
            let delta = gap(best.along, offset, direction)
            return delta > 45 ? (stop.name, delta) : nil
        }.sorted { $0.delta < $1.delta }
        let passing = upcoming.filter { $0.delta < ahead }.map { (name: $0.name, meters: ahead - $0.delta) }
        return ShuttleCandidate(vehicle: vehicle, distance: atStop ? 0 : ahead,
            next: upcoming.first?.name, passing: atStop ? [] : passing, atStop: atStop)
    }
}

/// Per-watch state. A stationary GPS fix, a reversing bus, and an unchanged
/// timestamp cannot independently trigger a departure prompt.
struct ShuttleWatch {
    let id: String
    let expires: Date
    let threshold: Int
    private var previous: [String: (date: Date, meters: Double)] = [:]
    init(id: String = UUID().uuidString, now: Date, threshold: Int) {
        self.id = id
        self.expires = now.addingTimeInterval(1800)
        self.threshold = threshold
    }

    mutating func match(_ candidates: [ShuttleCandidate], now: Date) -> ShuttleCandidate? {
        guard now < expires else { return nil }
        for bus in candidates.sorted(by: { $0.distance < $1.distance }) {
            let stamp = bus.vehicle.updatedAt
            guard (-5...30).contains(now.timeIntervalSince(stamp)), bus.vehicle.online else { continue }
            let old = previous[bus.id]
            if let old, stamp <= old.date { continue }
            previous[bus.id] = (stamp, bus.distance)
            guard bus.vehicle.moving != false, !bus.atStop, bus.distance <= Double(threshold), bus.distance > 45 else { continue }
            if let old, stamp.timeIntervalSince(old.date) <= 35 {
                let traveled = old.meters - bus.distance
                guard traveled >= 3, traveled < 40 + stamp.timeIntervalSince(old.date) * 15 else { continue }
            } else if bus.vehicle.moving != true {
                continue
            }
            return bus
        }
        return nil
    }
}
