import Foundation

public enum Campus: String, CaseIterable, Identifiable, Codable, Sendable {
    case yuehai = "yuehai"
    case lihu = "lihu"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .yuehai: return "粤海校区"
        case .lihu: return "丽湖校区"
        }
    }

    /// Verified from `/ic-web/roomMenu` (`id: 1` 粤海校区, `id: 2` 丽湖校区).
    public var libraryCampusId: Int {
        switch self {
        case .yuehai: return 1
        case .lihu: return 2
        }
    }
}

public enum DataSourceKind: Equatable, Codable, Sendable {
    case mock(label: String)
    case live

    public var isMock: Bool {
        if case .mock = self { return true }
        return false
    }
}

public enum ServiceErrorKind: Equatable, Sendable {
    case authExpired
    case campusNetworkRequired
    case networkUnavailable
    case serverError(code: String?)
    case parseError
}

/// Explicitly separates empty availability from errors, staleness, auth expiry, and campus-network failures
/// so unreadable data is never misreported as "no available slots".
public enum DataLoadState<Payload: Sendable>: Sendable {
    case idle
    case loading(previous: Payload?, lastUpdatedAt: Date?)
    case loaded(data: Payload, updatedAt: Date, source: DataSourceKind)
    case stale(data: Payload, updatedAt: Date, source: DataSourceKind, reason: String)
    case failed(kind: ServiceErrorKind, message: String, cached: Payload?, lastUpdatedAt: Date?)

    public var payload: Payload? {
        switch self {
        case .idle:
            return nil
        case .loading(let previous, _):
            return previous
        case .loaded(let data, _, _), .stale(let data, _, _, _):
            return data
        case .failed(_, _, let cached, _):
            return cached
        }
    }

    public var lastUpdatedAt: Date? {
        switch self {
        case .idle:
            return nil
        case .loading(_, let lastUpdatedAt):
            return lastUpdatedAt
        case .loaded(_, let updatedAt, _), .stale(_, let updatedAt, _, _):
            return updatedAt
        case .failed(_, _, _, let lastUpdatedAt):
            return lastUpdatedAt
        }
    }

    public var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    public var isMockData: Bool {
        switch self {
        case .loaded(_, _, let source), .stale(_, _, let source, _):
            return source.isMock
        default:
            return false
        }
    }

    public var errorKind: ServiceErrorKind? {
        if case .failed(let kind, _, _, _) = self { return kind }
        return nil
    }
}

public struct ReservationPortalTarget: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let systemTitle: String
    public let url: URL
    public let fallbackOfficialURL: URL
    public let selectionSummary: String
    public let isMockTarget: Bool

    public init(
        id: UUID = UUID(),
        systemTitle: String,
        url: URL,
        fallbackOfficialURL: URL? = nil,
        selectionSummary: String,
        isMockTarget: Bool
    ) {
        self.id = id
        self.systemTitle = systemTitle
        self.url = url
        self.fallbackOfficialURL = fallbackOfficialURL ?? url
        self.selectionSummary = selectionSummary
        self.isMockTarget = isMockTarget
    }
}

public enum SZUDateFormatting {
    public static func ymdString(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = CommunityScheduleClock.calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    public static func compactYMDString(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = CommunityScheduleClock.calendar.timeZone
        formatter.dateFormat = "yyyyMMdd"
        return formatter.string(from: date)
    }

    public static func shortDateLabel(for date: Date, calendar: Calendar? = nil) -> String {
        let calendar = calendar ?? CommunityScheduleClock.calendar
        if calendar.isDateInToday(date) {
            return "今天 (\(monthDay(date)))"
        }
        if calendar.isDateInTomorrow(date) {
            return "明天 (\(monthDay(date)))"
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = CommunityScheduleClock.calendar.timeZone
        formatter.dateFormat = "M月d日 E"
        return formatter.string(from: date)
    }

    public static func timeString(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = CommunityScheduleClock.calendar.timeZone
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func monthDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = CommunityScheduleClock.calendar.timeZone
        formatter.dateFormat = "M/d"
        return formatter.string(from: date)
    }
}
