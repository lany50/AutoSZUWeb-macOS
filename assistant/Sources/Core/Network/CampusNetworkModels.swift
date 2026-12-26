import Foundation

/// 校园网认证引擎（AutoSZUWeb 常驻内核）对外发布的运行状态快照。
/// 数据来源：`~/Library/Application Support/AutoSZUWeb/runtime-status.json`（0600）。
public struct CampusNetworkSnapshot: Sendable, Equatable {
    public enum State: String, Sendable {
        case unknown
        case online
        case offline
        case authenticating
        case paused
        case waiting
        case attention

        public var displayName: String {
            switch self {
            case .online: return "可上网"
            case .offline: return "未认证"
            case .authenticating: return "认证中"
            case .paused: return "已暂停"
            case .waiting: return "待命"
            case .attention: return "需要处理"
            case .unknown: return "启动中"
            }
        }

        /// 是否代表「校园网当前可用」。
        public var isOnline: Bool { self == .online }
    }

    public var state: State = .unknown
    var checkSystemPath = false

    var needsSystemCheck: Bool {
        checkSystemPath && !ip.isEmpty && autoAuth && !retryBlocked && !authInProgress &&
            (state == .waiting || state == .attention)
    }

    func forDisplay(systemOnline: Bool) -> Self {
        var value = self
        if systemOnline && value.needsSystemCheck {
            value.state = .online
            value.latencyMs = -1
            value.nextCheckAt = nil
        }
        return value
    }

    var connectionTitle: String {
        guard state == .online else { return state.displayName }
        if !isRecognizedCampus { return "未识别到校园网" }
        return networkLabel == "深大教学区 SRun" ? "教学区 · 可上网" : "宿舍区 · 可上网"
    }

    public var stateText: String = ""
    public var detail: String = ""
    public var networkLabel: String = ""
    public var ip: String = ""
    public var latencyMs: Int = -1
    public var lastAuthTime: String = ""
    public var lastAuthMethod: String = ""
    public var lastAuthOK: Bool = false
    public var authCount: Int = 0
    public var authInProgress: Bool = false
    public var autoAuth: Bool = true
    public var retryText: String = ""
    public var retryBlocked = false
    public var monitorInterval: Int = 0
    public var probeCount: Int?
    public var nextCheckAt: Date?
    public var campusVerifiedAt: Date?
    public var updatedAt: Date?
    public var pid: Int32?
    public var version: String = ""

    public init() {}

    // Exact names emitted by Observation::PortalName. Unknown networks and
    // phone hotspots can also reach the Internet.
    var isRecognizedCampus: Bool {
        networkLabel == "深大教学区 SRun" || networkLabel == "深大宿舍区 ePortal"
    }

    /// 解析引擎写出的 JSON。字段缺失时保持默认值，不抛错。
    public init(json: [String: Any]) {
        if let raw = json["state"] as? String, let parsed = State(rawValue: raw) {
            state = parsed
        }
        checkSystemPath = json["check_system_path"] as? Bool ?? false
        stateText = json["state_text"] as? String ?? ""
        detail = json["detail"] as? String ?? ""
        networkLabel = json["network_label"] as? String ?? ""
        ip = json["ip"] as? String ?? ""
        latencyMs = json["latency_ms"] as? Int ?? -1
        lastAuthTime = json["last_auth_time"] as? String ?? ""
        lastAuthMethod = json["last_auth_method"] as? String ?? ""
        lastAuthOK = json["last_auth_ok"] as? Bool ?? false
        authCount = json["auth_count"] as? Int ?? 0
        authInProgress = json["auth_in_progress"] as? Bool ?? false
        autoAuth = json["auto_auth"] as? Bool ?? true
        retryText = json["retry_text"] as? String ?? ""
        retryBlocked = json["retry_blocked"] as? Bool ?? false
        monitorInterval = json["monitor_interval"] as? Int ?? 0
        probeCount = json["probe_count"] as? Int
        version = json["version"] as? String ?? ""
        if let pid = json["pid"] as? Int, let validPID = Int32(exactly: pid), validPID > 1 { self.pid = validPID }
        if let seconds = json["next_check_at"] as? Double, seconds > 0 {
            nextCheckAt = Date(timeIntervalSince1970: seconds)
        }
        if let seconds = json["updated_at"] as? Double, seconds > 0 {
            updatedAt = Date(timeIntervalSince1970: seconds)
        }
        if let seconds = json["campus_verified_at"] as? Double, seconds.isFinite, seconds > 0 {
            campusVerifiedAt = Date(timeIntervalSince1970: seconds)
        }
    }

    static let heartbeatTimeout: TimeInterval = 90

    func isStale(at now: Date) -> Bool {
        updatedAt.map { now.timeIntervalSince($0) >= Self.heartbeatTimeout } ?? false
    }

    /// An old heartbeat can identify a resident process, but cannot attest that the network is online.
    func displaySnapshot(at now: Date) -> Self {
        guard isStale(at: now) else { return self }
        var uncertain = Self()
        uncertain.state = .attention
        uncertain.stateText = "状态待更新"
        uncertain.detail = "上次校园网状态已过期，可刷新状态或运行诊断。"
        uncertain.updatedAt = updatedAt
        uncertain.pid = pid
        uncertain.autoAuth = autoAuth
        uncertain.version = version
        return uncertain
    }

    /// 面板上的一句话摘要。
    public var summary: String { summary(at: Date()) }

    var automaticLoginWarning: String? {
        guard autoAuth, retryBlocked, !retryText.isEmpty else { return nil }
        return retryText
    }

    func summary(at now: Date) -> String {
        switch state {
        case .online:
            if !isRecognizedCampus {
                return autoAuth ? "当前网络可上网，校园网自动认证待命" : "当前网络可上网，自动认证已关闭"
            }
            if let next = nextCheckAt {
                let remaining = next.timeIntervalSince(now)
                guard remaining > 0 else { return "外网可用 · 等待复查结果" }
                let seconds = Int(remaining.rounded(.up))
                return "外网可用 · \(seconds) 秒后复查"
            }
            return "外网可用"
        case .authenticating:
            return "正在提交认证…"
        case .offline:
            return retryText.isEmpty ? "门户未认证" : retryText
        case .paused:
            return detail.isEmpty ? "自动认证已暂停" : detail
        case .waiting:
            return retryText.isEmpty ? "自动认证待命" : retryText
        case .attention:
            return detail.isEmpty ? "需要处理" : detail
        case .unknown:
            return "正在启动认证内核…"
        }
    }
}

/// Only the local engine compares the complete card. A display hint, student
/// ID or payment password must never serve as a substitute.
enum CampusPasswordComparison: String, Equatable {
    case unavailable, matches, differs, updated
    case differentCard = "different_card"

    static func input(for identity: StoredCampusCredentials) -> String? {
        let card = identity.campusCardNumber, password = identity.password
        guard (1...128).contains(card.utf8.count), card.utf8.allSatisfy({ (48...57).contains($0) }),
              (1...512).contains(password.utf8.count), password.utf8.allSatisfy({ $0 >= 32 && $0 != 127 })
        else { return nil }
        return card + "\n" + password + "\n"
    }

    static func parse(status: Int32, output: String, applying: Bool) -> Self {
        struct Response: Decodable {
            struct Payload: Decodable { let comparison: String }
            let ok: Bool
            let data: Payload
        }
        guard status == 0, let result = try? JSONDecoder().decode(Response.self, from: Data(output.utf8)),
              result.ok, let value = Self(rawValue: result.data.comparison),
              (value != .updated || applying), (value != .differs || !applying)
        else { return .unavailable }
        return value
    }
}

struct CampusManualCheck: Equatable {
    let completedAt: Date
    let message: String
    let awaitingConnectivity: Bool

    func isSuperseded(by status: CampusNetworkSnapshot, at now: Date) -> Bool {
        guard awaitingConnectivity, status.state == .online, status.isRecognizedCampus,
              let published = status.updatedAt, published <= now, !status.isStale(at: now),
              let verified = status.campusVerifiedAt else { return false }
        // A heartbeat, a recognized portal and a healthy proxy can all coexist with
        // a broken physical link. Only the engine can attest campus connectivity.
        return verified > completedAt && verified <= published
    }
}
