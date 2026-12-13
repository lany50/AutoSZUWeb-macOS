import Foundation
import Network
import Observation

public enum CampusNetworkStatus: Equatable, Sendable {
    case unknown
    case offline
    case campusIntranetReachable
    case offCampusOnly

    public var displayName: String {
        switch self {
        case .unknown: return "检测中"
        case .offline: return "网络已断开"
        case .campusIntranetReachable: return "校内网可达"
        case .offCampusOnly: return "校外网络"
        }
    }

    public var isOnline: Bool {
        self != .offline
    }

    /// Short badge label used in the panel header.
    public var badgeText: String {
        switch self {
        case .unknown: return "检测中"
        case .offline: return "断网"
        case .campusIntranetReachable: return "校内网"
        case .offCampusOnly: return "校外网"
        }
    }
}

/// The library and eHall can fail independently. Neither a portal redirect nor
/// a working phone hotspot is evidence of an available campus library.
struct ReservationReachability: Equatable, Sendable {
    let library: Bool
    let ehall: Bool

    var status: CampusNetworkStatus {
        library ? .campusIntranetReachable : (ehall ? .offCampusOnly : .offline)
    }

    private static let campusURL = URL(string: "http://172.31.3.96:81/ic-web/roomMenu")!
    private static let publicURL = URL(string: "https://ehall.szu.edu.cn/")!
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 4
        return URLSession(configuration: config)
    }()

    static func check() async -> Self {
        async let library = reachable(campusURL, timeout: 2.5)
        async let ehall = reachable(publicURL, timeout: 4)
        return await Self(library: library, ehall: ehall)
    }

    private static func reachable(_ url: URL, timeout: TimeInterval) async -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let finalURL = http.url else { return false }
        if url == campusURL {
            return validLibraryResponse(data, at: finalURL)
        }
        return finalURL.scheme == "https" && finalURL.host?.lowercased().hasSuffix(".szu.edu.cn") == true
    }

    static func validLibraryResponse(_ data: Data, at url: URL) -> Bool {
        guard url == campusURL,
              let menu = try? JSONDecoder().decode(ICApiEnvelope<[ICRoomMenuCampusDTO]>.self, from: data)
        else { return false }
        return (menu.code == 0 && menu.data != nil) || menu.code == 300
    }
}

@MainActor
@Observable
public final class NetworkMonitor {
    public private(set) var isConnected: Bool = true
    public private(set) var campusStatus: CampusNetworkStatus = .unknown
    public private(set) var lastCheckedAt: Date?
    public private(set) var isEhallReachable: Bool = false
    @ObservationIgnored var onRecovery: (@MainActor () -> Void)?
    var backgroundProbesEnabled = true {
        didSet {
            guard oldValue != backgroundProbesEnabled else { return }
            invalidateProbe()
            wakeDelay?.cancel()
            wakeID = nil
            needsRecovery = false
            if backgroundProbesEnabled, monitor != nil { scheduleProbe() }
        }
    }

    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var pathFollowup: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var wakeID: UUID?
    @ObservationIgnored private var wakeDelay: Task<Void, Never>?
    @ObservationIgnored private var needsRecovery = false
    private let queue = DispatchQueue(label: "com.szu.reservation-assistant.network-monitor")
    private let check: (@MainActor () async -> ReservationReachability)?

    public init() {
        if AppRuntime.isIsolated { check = nil }
        else { check = { await ReservationReachability.check() } }
    }

    /// Offline tests inject a local result. No NWPathMonitor or live probe is started.
    init(check: @escaping @MainActor () async -> ReservationReachability) {
        self.check = check
    }

    public func start() {
        guard !AppRuntime.isIsolated, monitor == nil else { return }
        let source = NWPathMonitor()
        monitor = source
        source.pathUpdateHandler = { [weak self, weak source] path in
            let connected = path.status == .satisfied
            Task { @MainActor [weak self, weak source] in
                guard let self, let source, source === self.monitor else { return }
                self.pathChanged(connected: connected)
            }
        }
        source.start(queue: queue)
    }

    public func stop() {
        monitor?.cancel()
        monitor = nil
        wakeDelay?.cancel()
        wakeID = nil
        needsRecovery = false
        invalidateProbe()
    }

    func pathChanged(connected: Bool) {
        isConnected = connected
        invalidateProbe()
        if connected {
            guard backgroundProbesEnabled else { return }
            scheduleProbe()
            // DHCP can complete before the portal lets requests through. A
            // subsequent authentication need not trigger another path event.
            if monitor != nil, wakeID == nil {
                pathFollowup = Task { [weak self] in
                    await self?.inFlight?.value
                    for delay in [4, 12] {
                        guard self?.campusStatus == .offline, !Task.isCancelled else { return }
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        guard self?.campusStatus == .offline, !Task.isCancelled else { return }
                        await self?.probeCampusNetwork()
                    }
                }
            }
        } else {
            campusStatus = .offline
            isEhallReachable = false
            lastCheckedAt = Date()
            needsRecovery = backgroundProbesEnabled
        }
    }

    private func invalidateProbe() {
        generation &+= 1
        inFlight?.cancel()
        pathFollowup?.cancel()
        pathFollowup = nil
        inFlight = nil
        isEhallReachable = false
        campusStatus = isConnected ? .unknown : .offline
    }

    /// Coalesce callers on the same path only. A late response on another
    /// path must never change the library proxy or report a new recovery.
    private func scheduleProbe() {
        guard isConnected, inFlight == nil, let check else { return }
        let path = generation
        inFlight = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await check()
            guard let self, self.generation == path, !Task.isCancelled else { return }
            self.inFlight = nil
            self.isEhallReachable = result.ehall
            self.campusStatus = result.status
            self.lastCheckedAt = Date()
            let restored = self.needsRecovery && result.status != .offline
            self.needsRecovery = self.backgroundProbesEnabled && result.status == .offline
            if self.hasService { self.wakeDelay?.cancel() }
            if restored, self.backgroundProbesEnabled, self.wakeID == nil { self.onRecovery?() }
        }
    }

    public func probeCampusNetwork() async {
        scheduleProbe()
        await inFlight?.value
    }

    /// Discard pre-sleep results and let the wake caller handle the first refresh.
    /// The regular path observer continues to catch reconnections after timeout.
    func waitForWakeRecovery(retryDelays: [Duration] = [.zero, .seconds(1), .seconds(3), .seconds(6), .seconds(12)]) async -> Bool {
        guard check != nil, backgroundProbesEnabled, !Task.isCancelled else { return false }
        let id = UUID()
        wakeDelay?.cancel()
        wakeID = id
        invalidateProbe()
        defer { if wakeID == id { wakeID = nil; wakeDelay = nil } }
        for delay in retryDelays {
            if delay > .zero {
                let sleeper = Task<Void, Never> { try? await Task.sleep(for: delay) }
                wakeDelay = sleeper
                await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
            }
            guard wakeID == id, !Task.isCancelled else { return false }
            if !hasService { await probeCampusNetwork() }
            guard wakeID == id, !Task.isCancelled else { return false }
            if hasService { return true }
        }
        return false
    }

    private var hasService: Bool {
        isConnected && (campusStatus == .campusIntranetReachable || isEhallReachable)
    }
}
