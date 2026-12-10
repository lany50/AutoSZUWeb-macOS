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

@MainActor
@Observable
public final class NetworkMonitor {
    public private(set) var isConnected: Bool = true
    public private(set) var campusStatus: CampusNetworkStatus = .unknown
    public private(set) var lastCheckedAt: Date?
    /// Whether the public eHall host answers at all (distinguishes "off campus" from "offline").
    public private(set) var isEhallReachable: Bool = false

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.szu.reservation-assistant.network-monitor")
    private var isStarted = false
    private var isProbing = false

    /// Read-only campus probe (the IC room menu is a tiny JSON document).
    private static let campusProbeURL = URL(string: "http://172.31.3.96:81/ic-web/roomMenu")!
    private static let publicProbeURL = URL(string: "https://ehall.szu.edu.cn/")!

    public init() {}

    public func start() {
        guard !AppRuntime.isIsolated, !isStarted else { return }
        isStarted = true
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isConnected = connected
                if !connected {
                    self.campusStatus = .offline
                    self.lastCheckedAt = Date()
                } else {
                    await self.probeCampusNetwork()
                }
            }
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false
        monitor.cancel()
    }

    /// Single-shot probe: campus intranet first, then the public host to separate
    /// "off campus" from "offline".
    public func probeCampusNetwork() async {
        guard !AppRuntime.isIsolated, !isProbing else { return }
        isProbing = true
        defer { isProbing = false }

        guard isConnected else {
            campusStatus = .offline
            lastCheckedAt = Date()
            return
        }

        if await reachable(Self.campusProbeURL, timeout: 2.5) {
            campusStatus = .campusIntranetReachable
            isEhallReachable = true
            lastCheckedAt = Date()
            return
        }

        let publicReachable = await reachable(Self.publicProbeURL, timeout: 4)
        isEhallReachable = publicReachable
        campusStatus = publicReachable ? .offCampusOnly : .offline
        lastCheckedAt = Date()
    }

    private func reachable(_ url: URL, timeout: TimeInterval) async -> Bool {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let (_, response) = try? await URLSession.shared.data(for: request),
           let http = response as? HTTPURLResponse {
            return (200..<400).contains(http.statusCode)
        }
        return false
    }
}
