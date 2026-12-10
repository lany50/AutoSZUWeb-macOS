import Foundation

public struct LibraryBookingRequest: Sendable, Equatable {
    public let devId: Int
    public let cabinName: String
    public let floor: String
    public let date: Date
    public let startTime: String // "HH:mm"
    public let endTime: String   // "HH:mm"

    public init(
        devId: Int,
        cabinName: String,
        floor: String,
        date: Date,
        startTime: String,
        endTime: String
    ) {
        self.devId = devId
        self.cabinName = cabinName
        self.floor = floor
        self.date = date
        self.startTime = startTime
        self.endTime = endTime
    }
}

public struct BookingSubmitResult: Sendable, Equatable {
    public let message: String
    public let requiresPayment: Bool
    public let followUpURL: URL?

    /// Present only when the submission response identifies an actual venue order.
    public let sportsOrderWID: String?

    public init(message: String, requiresPayment: Bool = false, followUpURL: URL? = nil, sportsOrderWID: String? = nil) {
        self.message = message
        self.requiresPayment = requiresPayment
        self.followUpURL = followUpURL
        self.sportsOrderWID = sportsOrderWID
    }
}

public enum ProviderError: Error, Equatable, Sendable {
    case authExpired(String)
    case campusNetworkRequired(String)
    case networkUnavailable(String)
    case serverError(code: String?, message: String)
    case parseError(String)

    public var kind: ServiceErrorKind {
        switch self {
        case .authExpired:
            return .authExpired
        case .campusNetworkRequired:
            return .campusNetworkRequired
        case .networkUnavailable:
            return .networkUnavailable
        case .serverError(let code, _):
            return .serverError(code: code)
        case .parseError:
            return .parseError
        }
    }

    public var userMessage: String {
        switch self {
        case .authExpired(let msg),
             .campusNetworkRequired(let msg),
             .networkUnavailable(let msg),
             .serverError(_, let msg),
             .parseError(let msg):
            return msg
        }
    }
}

public protocol LibraryProviderProtocol: Sendable {
    var sourceKind: DataSourceKind { get }
    func fetchSchedule(campus: Campus, date: Date, categoryId: Int?) async throws -> LibraryScheduleSnapshot
    func fetchMyReservations() async throws -> [MyReservationItem]
    func submitReservation(_ request: LibraryBookingRequest) async throws -> BookingSubmitResult
}

public extension LibraryProviderProtocol {
    func fetchSchedule(campus: Campus, date: Date) async throws -> LibraryScheduleSnapshot {
        try await fetchSchedule(campus: campus, date: date, categoryId: nil)
    }
}
