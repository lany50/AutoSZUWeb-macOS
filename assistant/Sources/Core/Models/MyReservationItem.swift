import Foundation

public enum ReservationSystemKind: String, CaseIterable, Codable, Sendable {
    case library = "图书馆"
    case sports = "体育场馆"
    case community = "学生社区空间"
}

public enum ReservationRecordStatus: String, Codable, Sendable {
    case upcoming = "待生效"
    case pendingPayment = "待支付"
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
        self.bookingResourceID = bookingResourceID
        self.priceText = priceText
        self.officialURL = officialURL
        self.isMockData = isMockData
    }
}

public enum ReservationSection: String, CaseIterable, Identifiable {
    case payment = "待支付"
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
    var rowID: String { "\(system.storageName)-\(id)" }

    var startDate: Date? {
        NotificationManager.parseStartDate(dateText: dateText, timeRange: timeRange)
    }

    func section(at now: Date) -> ReservationSection {
        switch status {
        case .pendingPayment: return .payment
        case .cancelled, .completed: return .history
        case .upcoming, .active:
            if let end = timeRange.split(separator: "-").last,
               var endDate = NotificationManager.parseStartDate(dateText: dateText, timeRange: String(end)) {
                if system == .community, let startDate, endDate <= startDate {
                    endDate = endDate.addingTimeInterval(24 * 3600) // School times are in Asia/Shanghai.
                }
                if endDate <= now { return .history }
            }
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
            if let x = a.start, let y = b.start, x != y { return a.section == .history ? x > y : x < y }
            if (a.start != nil) != (b.start != nil) { return a.start != nil }
            return a.item.rowID < b.item.rowID
        }.map(\.item)
    }
}
