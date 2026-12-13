import AppKit
import Observation

@MainActor @Observable
final class ShuttleStore {
    static let intervals = [200, 300, 400, 500, 600, 700, 800, 1000, 1200]
    private let defaults: UserDefaults
    private let service = ShuttleService()
    private(set) var campus: Campus
    private(set) var originName = ""
    private(set) var destinationName = ""
    private(set) var direction = ShuttleDirection.clockwise
    private(set) var threshold: Int
    private(set) var circuit: ShuttleCircuit?
    private(set) var snapshot: ShuttleSnapshot?
    private(set) var problem: String?
    private(set) var message: String?
    private(set) var loading = false
    private(set) var authorizing = false
    private(set) var watch: ShuttleWatch?
    private(set) var alert: String?
    private(set) var alertTime: Date?
    private(set) var notificationsAllowed = false
    private(set) var now = Date()
    var mapOpen = false { didSet { if oldValue != mapOpen { updatePolling() } } }
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var delivering: Task<Void, Never>?
    @ObservationIgnored private var requestID = 0
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var errors = 0
    @ObservationIgnored private var alertID: String?
    @ObservationIgnored private var wake: NSObjectProtocol?

    init(defaults: UserDefaults) {
        self.defaults = defaults
        campus = defaults.string(forKey: "shuttle.campus").flatMap(Campus.init(rawValue:)) ?? .yuehai
        let meters = defaults.integer(forKey: "shuttle.threshold")
        threshold = Self.intervals.contains(meters) ? meters : 600
        restore()
        if !AppRuntime.isIsolated {
            wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.afterWake() }
                }
        }
    }

    private var prefix: String { "shuttle.\(campus.rawValue)." }
    private func restore() {
        originName = defaults.string(forKey: prefix + "from") ?? ""
        destinationName = defaults.string(forKey: prefix + "to") ?? ""
        direction = defaults.string(forKey: prefix + "direction").flatMap(ShuttleDirection.init(rawValue:)) ?? .clockwise
    }

    var stops: [ShuttleStop] { circuit?.stops ?? [] }
    var origin: ShuttleStop? { stops.first { $0.name == originName } }
    var destination: ShuttleStop? { stops.first { $0.name == destinationName } }
    var waiting: Bool { watch != nil }
    var routeText: String {
        guard !originName.isEmpty, !destinationName.isEmpty else { return "选择上下车站" }
        return "\(originName) → \(destinationName)"
    }
    var trip: [ShuttleStop] {
        guard let circuit, let origin, let destination else { return [] }
        return circuit.ride(from: origin, to: destination, direction: direction)
    }

    var directionText: String {
        guard let first = trip.first else { return direction.name }
        return "\(direction.name) · 往\(first.name)"
    }

    func selectCampus(_ value: Campus) {
        guard campus != value else { return }
        stop()
        invalidateRead()
        campus = value
        defaults.set(value.rawValue, forKey: "shuttle.campus")
        restore()
        circuit = nil
        snapshot = nil
        problem = nil
        errors = 0
        refresh()
    }

    func select(from: String, to: String, preferred: ShuttleDirection? = nil) {
        guard from != to else { return }
        stop()
        originName = from
        destinationName = to
        if let preferred { direction = preferred }
        else if let origin, let destination, let circuit { direction = circuit.shortest(from: origin, to: destination) }
        defaults.set(from, forKey: prefix + "from")
        defaults.set(to, forKey: prefix + "to")
        defaults.set(direction.rawValue, forKey: prefix + "direction")
    }

    func chooseThreshold(_ value: Int) {
        guard Self.intervals.contains(value), !waiting else { return }
        threshold = value
        defaults.set(value, forKey: "shuttle.threshold")
    }

    var healthy: Bool {
        guard problem == nil, let snapshot, snapshot.sourceOK else { return false }
        return (-5...30).contains(max(now, .now).timeIntervalSince(snapshot.fetchedAt))
    }

    var candidates: [ShuttleCandidate] {
        guard healthy, let origin, destination != nil, let circuit, let snapshot else { return [] }
        let at = max(now, .now)
        return snapshot.vehicles.compactMap {
            circuit.approach($0, boarding: origin, direction: direction, now: at)
        }.sorted { $0.distance < $1.distance }
    }

    var emptyText: String {
        if let problem { return problem }
        guard let snapshot else { return "正在读取学校乘车看板…" }
        guard healthy else { return "学校定位源暂未更新，已暂停判断" }
        guard circuit != nil else { return "暂时无法核对路线，请查看学校地图" }
        if trip.isEmpty { return "请重新选择上车站和目的地" }
        let vehicles = snapshot.vehicles
        if vehicles.isEmpty { return "学校暂未显示车辆" }
        let current = vehicles.filter { $0.online && (-5...30).contains(max(now, .now).timeIntervalSince($0.updatedAt)) }
        if current.isEmpty { return "车辆定位已过期，等待新位置" }
        if current.allSatisfy({ $0.direction == direction.reverse.rawValue }) { return "当前只看到反方向的车" }
        return "暂时没有能确认方向和位置的来车"
    }

    var chip: String? {
        if let alertTime, max(now, .now).timeIntervalSince(alertTime) < 90, alert != nil { return "小巴提醒" }
        guard waiting, let watch, watch.expires > max(now, .now) else { return nil }
        guard let first = candidates.first else { return "等车中" }
        return first.atStop ? "站旁" : "车 " + first.distanceText.replacingOccurrences(of: " ", with: "")
    }

    private var needsUpdates: Bool { (visible && !mapOpen) || waiting }
    func setVisible(_ shown: Bool) {
        guard shown != visible else { return }
        visible = shown
        updatePolling()
    }

    private func invalidateRead() {
        requestID += 1
        request?.cancel()
        request = nil
        lastAttempt = nil
        loading = false
    }

    private func afterWake() {
        guard needsUpdates || alertTime != nil else { return }
        invalidateRead()
        snapshot = nil
        tick()
    }

    private func updatePolling() {
        guard !AppRuntime.isIsolated else { return }
        if !needsUpdates { invalidateRead() }
        guard needsUpdates || alertTime != nil else {
            poll?.cancel()
            poll = nil
            return
        }
        tick()
        guard poll == nil, needsUpdates || alertTime != nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        now = Date()
        if let watch, watch.expires <= now {
            finishWatch()
            message = "已等车 30 分钟，本次提醒已结束。"
            updatePolling()
            return
        }
        if let alertTime, now.timeIntervalSince(alertTime) >= 90 {
            self.alertTime = nil
            alert = nil
            updatePolling()
            return
        }
        guard needsUpdates else { return }
        let seconds = errors > 0 ? min(60, 12 * (1 << min(3, errors - 1))) : (waiting ? 6 : 12)
        if let lastAttempt, (0..<Double(seconds)).contains(now.timeIntervalSince(lastAttempt)) { return }
        refresh()
    }

    func refresh() {
        guard !AppRuntime.isIsolated, request == nil else { return }
        if let lastAttempt, (0..<3).contains(Date().timeIntervalSince(lastAttempt)) { return }
        loading = true
        requestID += 1
        let token = requestID, service = service, campus = campus
        lastAttempt = Date()
        request = Task { [weak self] in
            do {
                let data = try await service.load(campus: campus.rawValue)
                guard let self, token == self.requestID, !Task.isCancelled else { return }
                self.errors = 0
                self.receive(data)
            } catch {
                guard let self, token == self.requestID, !Task.isCancelled else { return }
                self.errors = min(self.errors + 1, 4)
                self.problem = error is ShuttleService.Failure ? error.localizedDescription : "暂时连不上小巴系统，稍后自动重试"
            }
            if let self, token == self.requestID {
                self.request = nil
                self.loading = false
            }
        }
    }

    func receive(_ data: ShuttleSnapshot) {
        now = Date()
        problem = nil
        snapshot = data
        circuit = data.routes.count == 1 ? data.routes.first.flatMap(ShuttleCircuit.init) : nil
        if let circuit, originName.isEmpty, destinationName.isEmpty {
            let stops = circuit.stops
            if let start = stops.first, let end = stops.dropFirst().first {
                select(from: start.name, to: end.name)
            }
        }
        guard var pending = watch, pending.expires > now, healthy, !trip.isEmpty else { return }
        let selected = pending.match(candidates, now: now)
        watch = pending
        guard let selected else { return }
        let title = "\(selected.vehicle.name)快到\(originName)了"
        let body = "\(directionText)，距上车站约 \(selected.distanceText)。请留意来车。"
        alertID = pending.id
        alert = "\(CommunityScheduleClock.time(now))  \(selected.vehicle.name) 距\(originName)约 \(selected.distanceText) · 已结束等车"
        alertTime = now
        finishWatch()
        updatePolling()
        guard notificationsAllowed, !AppRuntime.isIsolated else { return }
        delivering = Task { [weak self] in
            do {
                try await ShuttleAlerts.send(id: pending.id, title: title, body: body)
                if Task.isCancelled { ShuttleAlerts.cancel(id: pending.id) }
            } catch {
                if !Task.isCancelled { self?.message = "系统通知未送达，请查看菜单栏或检查通知权限。" }
            }
        }
    }

    func begin() async {
        guard !waiting, !authorizing, !trip.isEmpty, !AppRuntime.isIsolated else { return }
        stop()
        let token = revision
        authorizing = true
        let allowed = await ShuttleAlerts.authorize()
        guard token == revision else { return }
        authorizing = false
        guard !trip.isEmpty else { message = "请先核对站点"; return }
        notificationsAllowed = allowed
        if !allowed { message = "系统通知未开启。本次只在菜单栏提示，请在系统设置中允许通知。" }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                         reason: "按用户选择的站点短时核对小巴位置")
        watch = ShuttleWatch(now: Date(), threshold: threshold)
        // Only evaluate positions fetched after the rider tapped the button.
        invalidateRead()
        updatePolling()
    }

    private func finishWatch() {
        watch = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
    }

    func stop() {
        revision += 1
        authorizing = false
        finishWatch()
        alert = nil
        alertTime = nil
        message = nil
        delivering?.cancel()
        delivering = nil
        if let alertID { ShuttleAlerts.cancel(id: alertID); self.alertID = nil }
        updatePolling()
    }
}


#if DEBUG
extension ShuttleStore {
    /// Synthetic loop for the offline layout renderer only.
    func preview() {
        guard AppRuntime.isIsolated else { return }
        let names = ["湖畔广场", "西南宿舍区", "留学生楼", "西门", "师范学院", "星光书院",
                     "汇星楼", "北门", "聚翰斋", "校医院", "运动广场", "海滨小区", "朝夕楼"]
        func point(_ n: Double) -> ShuttlePoint {
            let a = n * 2 * Double.pi / Double(names.count)
            return ShuttlePoint(lat: 22.53 - cos(a) * 0.004, lng: 113.94 - sin(a) * 0.0043)
        }
        let stops = names.enumerated().map { ShuttleStop(id: String($0.offset), name: $0.element, point: point(Double($0.offset))) }
        let route = ShuttleRoute(id: "demo", name: "模拟环线", polyline: stops.map(\.point) + [point(0)], stops: stops)
        let car = ShuttleVehicle(id: "demo", name: "14 号车", routeID: route.id, position: point(8.8), updatedAt: .now,
            direction: "clockwise", forward: true, moving: true, heading: nil, online: true)
        select(from: names[0], to: names[5], preferred: .clockwise)
        receive(.init(routes: [route], vehicles: [car], sourceOK: true, fetchedAt: .now))
        watch = ShuttleWatch(now: .now, threshold: threshold)
    }
}
#endif
