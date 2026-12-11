import Foundation

/// A missing business receipt after sending the booking POST is different from
/// a local validation error or an explicit rejection from the school's API.
enum BookingReceiptError: Error {
    case missing
    case pending(URL, BookingReceiptKey)
    case ownerChanged

    static func read<T>(_ response: () async throws -> T) async throws -> T {
        do { return try await response() }
        catch {
            // Even an HTML login page or redirect after the POST cannot prove it wasn't accepted.
            // Business rejection codes are handled only after a valid school JSON envelope.
            throw Self.missing
        }
    }
}

enum BookingReceiptState: String, Codable, Sendable { case awaitingReceipt, confirmedInHistory, acceptedBySchool }

struct BookingReceiptKey: Hashable, Codable, Sendable {
    let owner: String
    let system: ReservationSystemKind
    let resource: String
    let date: String
    let time: String

    func matches(_ item: MyReservationItem) -> Bool {
        !item.isMockData && item.system == system && !resource.isEmpty && item.bookingResourceID == resource &&
        item.dateText == date && item.timeRange == time &&
        [.pendingPayment, .upcoming, .active].contains(item.status)
    }
}
