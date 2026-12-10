import Foundation

public enum SportsBookingMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case package = "1.0"
    case dismissal = "2.0"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .package: return "包场"
        case .dismissal: return "散场"
        }
    }
}

public enum SportsSlotStatus: String, Codable, Sendable {
    case available
    case reserved
    case unavailable

    public var displayName: String {
        switch self {
        case .available: return "可预约"
        case .reserved: return "已约满"
        case .unavailable: return "未开放"
        }
    }
}

public struct SportsTimeSlotOption: Identifiable, Hashable, Codable, Sendable {
    public let code: String
    public let isDisabled: Bool

    public var id: String { code }

    public init(code: String, isDisabled: Bool) {
        self.code = code
        self.isDisabled = isDisabled
    }
}

public struct SportsVenueSlot: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let campus: Campus
    public let sportType: String
    public let venueName: String
    public let courtNumber: String
    public let bookingMode: SportsBookingMode
    public let dateText: String
    public let timeRange: String
    public let status: SportsSlotStatus
    public let priceText: String?

    public let campusCode: String
    public let sportCode: String
    public let venueCode: String
    public let courtAreaCode: String
    public let courtWID: String

    public var canDirectBook: Bool {
        status == .available && !courtWID.isEmpty
    }

    public init(
        id: String,
        campus: Campus,
        sportType: String,
        venueName: String,
        courtNumber: String,
        bookingMode: SportsBookingMode,
        dateText: String,
        timeRange: String,
        status: SportsSlotStatus,
        priceText: String?,
        campusCode: String = "",
        sportCode: String = "",
        venueCode: String = "",
        courtAreaCode: String = "",
        courtWID: String = ""
    ) {
        self.id = id
        self.campus = campus
        self.sportType = sportType
        self.venueName = venueName
        self.courtNumber = courtNumber
        self.bookingMode = bookingMode
        self.dateText = dateText
        self.timeRange = timeRange
        self.status = status
        self.priceText = priceText
        self.campusCode = campusCode
        self.sportCode = sportCode
        self.venueCode = venueCode
        self.courtAreaCode = courtAreaCode
        self.courtWID = courtWID
    }

    public static let officialEntryURL = URL(
        string: "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/index.do?t_s=1705628616858#/sportVenue"
    )!

    public static let myBookingURL = URL(
        string: "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/index.do?t_s=1705628616858#/myBooking"
    )!
}

public struct SportsScheduleSnapshot: Codable, Sendable {
    public let campus: Campus
    public let date: Date
    public let availableDates: [String]
    public let sportTypes: [String]
    public let activeSportType: String
    /// Optional to keep older local cache snapshots readable.
    public let effectiveMode: SportsBookingMode?
    public let timeSlots: [SportsTimeSlotOption]
    public let selectedTimeRange: String?
    public let venues: [String]
    public let slots: [SportsVenueSlot]
    /// Refund pool balance returned by `getSelfMoney.do` (`ZJE`), distinct from school sports funding.
    public let refundBalanceText: String?
    public let isMockData: Bool

    public var hasPositiveRefundBalance: Bool {
        guard let text = refundBalanceText, let value = Double(text) else { return false }
        return value > 0.001
    }

    public init(
        campus: Campus,
        date: Date,
        availableDates: [String] = [],
        sportTypes: [String],
        activeSportType: String = "全部",
        effectiveMode: SportsBookingMode? = nil,
        timeSlots: [SportsTimeSlotOption] = [],
        selectedTimeRange: String? = nil,
        venues: [String],
        slots: [SportsVenueSlot],
        refundBalanceText: String? = nil,
        isMockData: Bool
    ) {
        self.campus = campus
        self.date = date
        self.availableDates = availableDates
        self.sportTypes = sportTypes
        self.activeSportType = activeSportType
        self.effectiveMode = effectiveMode
        self.timeSlots = timeSlots
        self.selectedTimeRange = selectedTimeRange
        self.venues = venues
        self.slots = slots
        self.refundBalanceText = refundBalanceText
        self.isMockData = isMockData
    }
}
