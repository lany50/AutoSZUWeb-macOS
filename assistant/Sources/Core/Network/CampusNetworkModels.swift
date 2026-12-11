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
            case .online: return "已认证"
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
    public var monitorInterval: Int = 0
    public var nextCheckAt: Date?
    public var updatedAt: Date?
    public var pid: Int32?
    public var version: String = ""

    public init() {}

    /// 解析引擎写出的 JSON。字段缺失时保持默认值，不抛错。
    public init(json: [String: Any]) {
        if let raw = json["state"] as? String, let parsed = State(rawValue: raw) {
            state = parsed
        }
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
        monitorInterval = json["monitor_interval"] as? Int ?? 0
        version = json["version"] as? String ?? ""
        if let pid = json["pid"] as? Int, let validPID = Int32(exactly: pid), validPID > 1 { self.pid = validPID }
        if let seconds = json["next_check_at"] as? Double, seconds > 0 {
            nextCheckAt = Date(timeIntervalSince1970: seconds)
        }
        if let seconds = json["updated_at"] as? Double, seconds > 0 {
            updatedAt = Date(timeIntervalSince1970: seconds)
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

    func summary(at now: Date) -> String {
        switch state {
        case .online:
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
