import Foundation

/// The resident publishes second-precision times. A new heartbeat alone
/// is not a completed probe: SetMonitoring(0, ..., true) marks its *start*.
struct CampusWakeMeasurement {
    static let timeout = 90
    let start: Date
    private let pid: Int32
    private let previousCount: Int
    private var sawCampus: Bool

    init?(at start: Date, previous: CampusNetworkSnapshot) {
        guard let pid = previous.pid, let count = previous.probeCount else { return nil }
        self.start = start
        self.pid = pid
        previousCount = count
        sawCampus = previous.isRecognizedCampus
    }

    enum Outcome: Equatable {
        case pending, discard, finished(CampusWakeHistory.Sample)
    }

    mutating func observe(_ snapshot: CampusNetworkSnapshot, now: Date) -> Outcome {
        guard snapshot.pid == pid, now >= start else { return .discard }
        let elapsed = now.timeIntervalSince(start)
        // The clock can jump on sleep. A long pause is not a network timeout.
        guard elapsed <= Double(Self.timeout + 10) else { return .discard }
        let wakeSecond = Date(timeIntervalSince1970: start.timeIntervalSince1970.rounded(.down))
        if let published = snapshot.updatedAt, published <= now,
           published >= wakeSecond, !snapshot.isStale(at: now),
           let count = snapshot.probeCount, count > previousCount {
            if snapshot.isRecognizedCampus { sawCampus = true }
            if snapshot.state == .online, snapshot.monitorInterval > 0,
               let next = snapshot.nextCheckAt {
                let finished = next.addingTimeInterval(-Double(snapshot.monitorInterval))
                if finished >= wakeSecond, finished <= published {
                    guard snapshot.isRecognizedCampus else { return .discard }
                    let seconds = Int(finished.timeIntervalSince(wakeSecond))
                    return .finished(seconds <= Self.timeout ? .online(seconds) : .timeout)
                }
            }
        }
        if elapsed >= Double(Self.timeout) { return sawCampus ? .finished(.timeout) : .discard }
        return .pending
    }
}

/// Persist durations only, never the wake timestamp, address or account.
struct CampusWakeHistory {
    enum Sample: Codable, Equatable {
        case online(Int), timeout

        var seconds: Int? {
            if case let .online(value) = self { return value }
            return nil
        }

        var label: String {
            switch self {
            case .online(0): return "不到 1 秒"
            case .online(let seconds): return "约 \(seconds) 秒"
            case .timeout: return "\(CampusWakeMeasurement.timeout) 秒内未确认"
            }
        }
    }

    private static let key = "campus-network.wake-history.v1"
    private static let limit = 20
    private let defaults: UserDefaults?
    private(set) var samples: [Sample] = []

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([Sample].self, from: data) {
            samples = Array(saved.filter { sample in
                guard let seconds = sample.seconds else { return true }
                return (0...CampusWakeMeasurement.timeout).contains(seconds)
            }.suffix(Self.limit))
        }
    }

    mutating func append(_ result: Sample) {
        samples.append(result)
        if samples.count > Self.limit { samples.removeFirst() }
        if let data = try? JSONEncoder().encode(samples) { defaults?.set(data, forKey: Self.key) }
    }

    mutating func clear() {
        samples.removeAll()
        defaults?.removeObject(forKey: Self.key)
    }

    var summary: String {
        guard let last = samples.last else { return "暂无校园网唤醒记录" }
        let durations = samples.compactMap(\.seconds).sorted()
        var text = "上次\(last.label) · 最近 \(samples.count) 次中 \(durations.count) 次确认外网可用"
        if durations.count >= 2 {
            let mid = durations.count / 2
            let median = Double(durations[mid] + durations[(durations.count - 1) / 2]) / 2
            text += " · 中位数 \(median.formatted()) 秒"
        }
        return text
    }
}

/// Explicit allowlist. Raw CLI output, event details, free text and even
/// masked address fields must never be passed through to the pasteboard.
struct CampusSupportReport {
    static func safeVersion(_ value: String?) -> String {
        guard let value, value.wholeMatch(of: /[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(-szu)?/) != nil else { return "未知" }
        return value
    }

    static func diagnosticSummary(_ data: [String: Any]) -> String {
        func yesNo(_ result: Any?) -> String {
            guard let result = result as? Bool else { return "未知" }
            return result ? "是" : "否"
        }
        let internet = data["internet"] as? [String: Any]
        func state(_ key: String) -> String {
            let route = internet?[key] as? [String: Any]
            switch route?["state"] as? String {
            case "online": return "可用"
            case "captive": return "受限"
            default: return "未知"
            }
        }
        let dns = data["dns"] as? [String: Any]
        let campus = data["campus"] as? [String: Any]
        let route = data["default_route"] as? [String: Any]
        return [
            "DNS 解析成功  \(yesNo(dns?["ok"]))",
            "识别到校园门户  \(yesNo(campus?["confirmed"]))",
            "默认路径  \(state("default_route"))",
            "物理直连  \(state("physical_direct"))",
            "隧道接管默认路由  \(yesNo(route?["tunnel_default"]))"
        ].joined(separator: "\n")
    }

    static func preview(engineVersion: String, snapshot: CampusNetworkSnapshot, history: CampusWakeHistory,
                        diagnostic: String?, bundle: Bundle = .main) -> String {
        let host = safeVersion(bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let build = Int(bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "").map(String.init) ?? "未知"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let state = snapshot.state == .online ? "外网可用" : snapshot.state.displayName
        return [
            "深大助手 \(host)（构建 \(build)） · 内核 \(safeVersion(engineVersion))",
            "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "当前状态  \(state)",
            "自动认证  \(snapshot.autoAuth ? "开" : "关")",
            "唤醒后联网  \(history.summary)",
            diagnostic.map { "上次手动诊断\n" + $0 } ?? "尚未运行手动诊断"
        ].joined(separator: "\n")
    }
}
