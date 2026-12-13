import Foundation

public enum ReservationSystemKind: String, CaseIterable, Codable, Sendable {
    case library = "图书馆"
    case sports = "体育场馆"
    case community = "学生社区空间"
}

public enum ReservationRecordStatus: String, Codable, Sendable {
    case upcoming = "待生效"
    case pendingPayment = "待支付"
    case unverified = "待核对"
    case active = "进行中"
    case completed = "已结束"
    case cancelled = "已取消"
}

public struct MyReservationItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let system: ReservationSystemKind
    public let title: String
    public let location: String
    public let dateText: String
    public let timeRange: String
    public let status: ReservationRecordStatus
    public let paymentOrderID: String?
    /// A different applicant cannot be safely associated with the active user's local history.
    let ownerMismatch: Bool?
    /// School order creation time. It is not a payment deadline.
    public let submittedAt: Date?
    /// Set only when the school row identifies the signed-in booking account, resource, order and status.
    public let bookingResourceID: String?
    public let priceText: String?
    public let officialURL: URL
    public let isMockData: Bool

    public init(
        id: String,
        system: ReservationSystemKind,
        title: String,
        location: String,
        dateText: String,
        timeRange: String,
        status: ReservationRecordStatus,
        priceText: String? = nil,
        paymentOrderID: String? = nil,
        ownerMismatch: Bool? = nil,
        submittedAt: Date? = nil,
        bookingResourceID: String? = nil,
        officialURL: URL,
        isMockData: Bool
    ) {
        self.id = id
        self.system = system
        self.title = title
        self.location = location
        self.dateText = dateText
        self.timeRange = timeRange
        self.status = status
        self.paymentOrderID = paymentOrderID?.isEmpty == false ? paymentOrderID : nil
        self.submittedAt = submittedAt
        self.ownerMismatch = ownerMismatch
        self.bookingResourceID = bookingResourceID
        self.priceText = priceText
        self.officialURL = officialURL
        self.isMockData = isMockData
    }
}

public enum ReservationSection: String, CaseIterable, Identifiable {
    case payment = "待支付"
    case unverified = "请在学校记录核对"
    case upcoming = "即将开始与进行中"
    case history = "历史记录"
    public var id: Self { self }
}

extension ReservationSystemKind {
    var storageName: String {
        switch self { case .library: "library"; case .sports: "sports"; case .community: "community" }
    }
    var symbol: String {
        switch self { case .library: "books.vertical"; case .sports: "sportscourt"; case .community: "building.2" }
    }
}

extension MyReservationItem {
    /// The provider may return multiple applicants for receipt matching. An ambiguous
    /// history read cannot overwrite this account's prior snapshot or withdraw its alerts.
    static func checkHistoryOwner(_ items: [Self]) throws {
        guard !items.contains(where: { $0.ownerMismatch == true }) else {
            throw ProviderError.parseError("学校记录含其他申请人，已保留上次记录，请在官网核对账号和同行人。")
        }
    }

    var rowID: String { "\(system.storageName)-\(id)" }

    var startDate: Date? {
        NotificationManager.parseStartDate(dateText: dateText, timeRange: timeRange)
    }

    var endDate: Date? {
        let parts = timeRange.split(separator: "-")
        guard parts.count == 2, let startDate else { return nil }
        let end = parts[1].trimmingCharacters(in: .whitespaces)
        if end == "24:00" {
            return NotificationManager.parseStartDate(dateText: dateText, timeRange: "00:00")?.addingTimeInterval(86_400)
        }
        guard let date = NotificationManager.parseStartDate(dateText: dateText, timeRange: end),
              date != startDate else { return nil }
        if date < startDate {
            return system == .community ? date.addingTimeInterval(86_400) : nil
        }
        return date
    }

    /// Allow-list just the appointment details, never internal IDs, amounts, account or portal URLs.
    var shareText: String {
        [title, location, "\(dateText) \(timeRange)"].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func paymentAge(at now: Date) -> String? {
        guard status == .pendingPayment, let submittedAt, submittedAt <= now else { return nil }
        let minutes = Int(now.timeIntervalSince(submittedAt) / 60)
        if minutes < 1 { return "刚刚下单" }
        if minutes < 60 { return "已下单 \(minutes) 分钟" }
        return "已下单 \(minutes / 60) 小时 \(minutes % 60) 分钟"
    }

    func section(at now: Date) -> ReservationSection {
        switch status {
        case .pendingPayment: return .payment
        case .unverified: return .unverified
        case .cancelled, .completed: return .history
        case .upcoming, .active:
            if let endDate, endDate <= now { return .history }
            return .upcoming
        }
    }

    static func ordered(_ items: [Self], at now: Date = Date()) -> [Self] {
        let keyed = items.map { (item: $0, section: $0.section(at: now), start: $0.startDate) }
        return keyed.sorted { a, b in
            if a.section != b.section {
                let sections = ReservationSection.allCases
                return sections.firstIndex(of: a.section)! < sections.firstIndex(of: b.section)!
            }
            if a.section == .payment, a.item.submittedAt != b.item.submittedAt {
                return (a.item.submittedAt ?? .distantFuture) < (b.item.submittedAt ?? .distantFuture)
            }
            if let x = a.start, let y = b.start, x != y { return a.section == .history ? x > y : x < y }
            if (a.start != nil) != (b.start != nil) { return a.start != nil }
            return a.item.rowID < b.item.rowID
        }.map(\.item)
    }
}

/// The manager may remove obsolete reminders only after a source returns a complete snapshot.
/// Reject changing totals, duplicate rows and missing stable keys instead of returning a partial success.
struct ReservationHistoryPages {
    let pageSize: Int
    private(set) var number = 1
    private var total: Int?
    private var ids = Set<String>()

    init(pageSize: Int) { self.pageSize = pageSize }

    mutating func isComplete(ids pageIDs: [String], total: Int?) throws -> Bool {
        let invalid = ProviderError.parseError("学校预约记录分页不完整，请稍后重试。已保留上次同步结果。")
        guard pageIDs.count <= pageSize, number == 1 || total == self.total else { throw invalid }
        self.total = total
        for id in pageIDs {
            guard !id.isEmpty, ids.insert(id).inserted else { throw invalid }
        }
        if let total {
            guard ids.count <= total else { throw invalid }
            if ids.count == total { return true }
            guard !pageIDs.isEmpty else { throw invalid }
        } else if pageIDs.count < pageSize {
            return true
        }
        // Bound even malformed services that ignore the page parameter and invent fresh row IDs.
        guard number < 100 else { throw invalid }
        number += 1
        return false
    }
}
