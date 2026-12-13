import Foundation

struct ShuttlePoint: Hashable, Decodable, Sendable {
    let lat: Double
    let lng: Double
    fileprivate var valid: Bool { (-90...90).contains(lat) && (-180...180).contains(lng) }
}

struct ShuttleStop: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let point: ShuttlePoint
}

struct ShuttleRoute: Identifiable, Sendable {
    let id: String
    let name: String
    let polyline: [ShuttlePoint]
    let stops: [ShuttleStop]
}

struct ShuttleVehicle: Identifiable, Sendable {
    let id: String
    let name: String
    let routeID: String
    let position: ShuttlePoint
    let updatedAt: Date
    let direction: String?
    let forward: Bool?
    let moving: Bool?
    let heading: Double?
    let online: Bool
}

struct ShuttleSnapshot: Sendable {
    let routes: [ShuttleRoute]
    let vehicles: [ShuttleVehicle]
    let sourceOK: Bool
    let fetchedAt: Date
}

/// Follow no redirects automatically. Only the public home page may supply a preview directory.
private final class ShuttleSessionPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}

actor ShuttleService {
    enum Failure: LocalizedError {
        case campus, endpoint, payload, mock
        var errorDescription: String? {
            switch self {
            case .campus: "小巴数据与所选校区不一致。"
            case .endpoint: "小巴服务入口暂不可用，下次刷新会重新获取入口。"
            case .payload: "小巴数据不完整，暂时无法核对。"
            case .mock: "学校当前返回演示数据，无法展示为实时车辆。"
            }
        }
    }

    private static let home = URL(string: "https://kpeak.szu.edu.cn:8443/")!
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        return URLSession(configuration: configuration, delegate: ShuttleSessionPolicy(), delegateQueue: nil)
    }()

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let transport: Transport
    private let now: @Sendable () -> Date
    private var directory: URL?
    private var routesByCampus: [String: (saved: Date, routes: [ShuttleRoute])] = [:]

    init() {
        self.init(transport: { request in
            let (bytes, response) = try await ShuttleService.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.endpoint }
            return (bytes, http)
        }, now: { Date() })
    }

    init(transport: @escaping Transport, now: @escaping @Sendable () -> Date) {
        self.transport = transport
        self.now = now
    }

    func load(campus: String) async throws -> ShuttleSnapshot {
        guard campus == "yuehai" || campus == "lihu" else { throw Failure.campus }
        let base = try await resolve()
        do {
            async let vehicles: [Vehicle] = read(base, "campuses/\(campus)/vehicles")
            async let status = sourceStatus(base)
            let routes = try await routes(campus, base: base)
            let (rows, health) = try await (vehicles, status)
            try Task.checkCancellation()
            let time = now()
            let routeIDs = Set(routes.map(\.id))
            guard Set(rows.map(\.id)).count == rows.count else { throw Failure.payload }
            let valid = try rows.map { row in
                guard row.campusId == campus else { throw Failure.campus }
                guard routeIDs.contains(row.routeId) else { throw Failure.payload }
                return try row.value(now: time)
            }
            return ShuttleSnapshot(routes: routes, vehicles: valid,
                sourceOK: health?.isHealthy(at: time) == true, fetchedAt: time)
        } catch {
            if !Task.isCancelled { invalidate(base) }
            throw error
        }
    }

    private func invalidate(_ base: URL) {
        guard directory == base else { return }
        directory = nil
        routesByCampus.removeAll()
    }

    private func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        let (data, response) = try await transport(request)
        guard response.url == url, data.count < 2_000_000 else { throw Failure.endpoint }
        return (data, response)
    }

    private func resolve() async throws -> URL {
        if let directory { return directory }
        let (_, response) = try await get(Self.home)
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location"),
              let target = URL(string: location, relativeTo: Self.home)?.absoluteURL,
              let parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == Self.home.host,
              parts.port == Self.home.port, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.wholeMatch(of: /\/preview\/[A-Za-z0-9_-]+\/?/) != nil else {
            throw Failure.endpoint
        }
        let base = target.appendingPathComponent("api", isDirectory: true)
        directory = base
        return base
    }

    private struct Envelope<T: Decodable>: Decodable {
        let data: T
        let mock: Bool
    }

    private func read<T: Decodable>(_ base: URL, _ path: String) async throws -> T {
        let (bytes, response) = try await get(base.appendingPathComponent(path))
        guard response.statusCode == 200 else { throw Failure.endpoint }
        guard let envelope = try? JSONDecoder().decode(Envelope<T>.self, from: bytes) else { throw Failure.payload }
        guard !envelope.mock else { throw Failure.mock }
        return envelope.data
    }

    private struct Route: Decodable {
        let id, name, campusId: String
        let polyline: [ShuttlePoint]
        let stopIds: [String]
    }

    private struct Stop: Decodable {
        let id, name, campusId: String
        let lat, lng: Double
    }

    private func routes(_ campus: String, base: URL) async throws -> [ShuttleRoute] {
        if let cached = routesByCampus[campus], (0..<900).contains(now().timeIntervalSince(cached.saved)) {
            return cached.routes
        }
        let records: [Route] = try await read(base, "campuses/\(campus)/routes")
        guard !records.isEmpty, Set(records.map(\.id)).count == records.count else { throw Failure.payload }
        var routes: [ShuttleRoute] = []
        for route in records {
            guard route.campusId == campus else { throw Failure.campus }
            guard route.id.wholeMatch(of: /[A-Za-z0-9:_-]+/) != nil, !route.name.isEmpty,
                  route.polyline.count >= 2, route.polyline.allSatisfy(\.valid),
                  route.stopIds.count >= 2, Set(route.stopIds).count == route.stopIds.count else { throw Failure.payload }
            let stops: [Stop] = try await read(base, "routes/\(route.id)/stops")
            var named: [String: ShuttleStop] = [:]
            for stop in stops {
                guard stop.campusId == campus else { throw Failure.campus }
                let point = ShuttlePoint(lat: stop.lat, lng: stop.lng)
                guard !stop.id.isEmpty, !stop.name.isEmpty, point.valid, named[stop.id] == nil else { throw Failure.payload }
                named[stop.id] = ShuttleStop(id: stop.id, name: stop.name, point: point)
            }
            let sorted = route.stopIds.compactMap { named[$0] }
            guard sorted.count == route.stopIds.count else { throw Failure.payload }
            routes.append(ShuttleRoute(id: route.id, name: route.name, polyline: route.polyline, stops: sorted))
        }
        if base == directory { routesByCampus[campus] = (now(), routes) }
        return routes
    }

    private struct Status: Decodable {
        let state: String
        let lastSuccessAt: String?
        let stale: Bool

        func isHealthy(at time: Date) -> Bool {
            guard state == "ok", !stale, let success = ShuttleService.timestamp(lastSuccessAt) else { return false }
            return (0...30).contains(time.timeIntervalSince(success))
        }
    }

    private func sourceStatus(_ base: URL) async throws -> Status? {
        do {
            let status: Status = try await read(base, "source-status")
            return status
        } catch Failure.mock { throw Failure.mock }
        catch {
            try Task.checkCancellation()
            // A missing health feed does not turn a real vehicle list into an empty one.
            if error is Failure { invalidate(base) }
            return nil
        }
    }

    private static func timestamp(_ value: String?) -> Date? {
        guard let value else { return nil }
        return (try? Date(value, strategy: .iso8601)) ??
            (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    private struct Direction: Decodable {
        let direction, effectiveDate, routeId, observedAt, confirmedAt: String?
        let forward, moving: Bool?

        var known: String? {
            direction == "clockwise" || direction == "counterclockwise" ? direction : nil
        }
    }

    private struct Vehicle: Decodable {
        let id, name, campusId, routeId, updatedAt, status: String
        let position: ShuttlePoint
        let heading: Double?
        let headingKnown: Bool?
        let stableDirection, directionAssignment, motion: Direction?

        func value(now: Date) throws -> ShuttleVehicle {
            guard !id.isEmpty, !name.isEmpty, position.valid, let updated = ShuttleService.timestamp(updatedAt) else {
                throw Failure.payload
            }
            let localDate = now.addingTimeInterval(8 * 3600).ISO8601Format(.iso8601.year().month().day())
            var chosen: String?
            if let stable = stableDirection, stable.routeId == routeId, stable.effectiveDate == localDate,
               let confirmed = ShuttleService.timestamp(stable.confirmedAt), confirmed.timeIntervalSince(now) <= 5 {
                chosen = stable.known
            }
            if chosen == nil, let daily = directionAssignment, daily.routeId == nil || daily.routeId == routeId,
               daily.effectiveDate == localDate || daily.effectiveDate == "always" {
                chosen = daily.known
            }
            var recent: Direction?
            if let motion, let seen = ShuttleService.timestamp(motion.observedAt),
               (-5...90).contains(updated.timeIntervalSince(seen)), (-5...90).contains(now.timeIntervalSince(seen)) {
                recent = motion
                if let direction = motion.known {
                    if chosen == nil { chosen = direction }
                    else if direction != chosen, motion.moving == true, now.timeIntervalSince(seen) <= 30 { chosen = nil }
                }
            }
            let forward = chosen != nil && chosen == recent?.known ? recent?.forward : nil
            return ShuttleVehicle(id: id, name: name, routeID: routeId, position: position, updatedAt: updated,
                direction: chosen, forward: forward, moving: recent?.moving,
                heading: headingKnown == true ? heading : nil, online: status == "online")
        }
    }
}
