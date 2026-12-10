import Foundation

public protocol SportsProviderProtocol: Sendable {
    var sourceKind: DataSourceKind { get }
    func fetchSchedule(
        campus: Campus,
        date: Date,
        sportType: String?,
        bookingMode: SportsBookingMode,
        selectedTimeRange: String?
    ) async throws -> SportsScheduleSnapshot
    func fetchMyReservations() async throws -> [MyReservationItem]
    func submitReservation(slot: SportsVenueSlot) async throws -> BookingSubmitResult
}

public extension SportsProviderProtocol {
    func fetchSchedule(
        campus: Campus,
        date: Date,
        sportType: String? = nil,
        bookingMode: SportsBookingMode = .package
    ) async throws -> SportsScheduleSnapshot {
        try await fetchSchedule(
            campus: campus,
            date: date,
            sportType: sportType,
            bookingMode: bookingMode,
            selectedTimeRange: nil
        )
    }
}
