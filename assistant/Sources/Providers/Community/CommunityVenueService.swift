import Foundation

struct CommunityVenue: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let campus: String
    let community: String
    let typeName: String
    let isOpen: Bool
    var venueDescription: String? = nil
    var openingMask: UInt64? = nil
    var advanceDays: Int? = nil
    var offsetMinutes = 0
    var samePersonMaxReservationPerDay: Int? = nil
    // The official timetable component defaults maxTimePerDay to two if omitted.
    var dailySlotLimit: Int { max(0, min(4, samePersonMaxReservationPerDay ?? 2)) }
    var isInterview: Bool { typeName == "网络面试间" }
}

struct CommunityVenueDay: Hashable, Sendable {
    let date: String
    let slots: [CommunityVenueSlot]
}
enum CommunitySlotStatus: Hashable, Sendable {
    case available, reserved, locked, unavailable

    init(schoolValue: Int) {
        switch schoolValue {
        case 1: self = .available
        case 0: self = .reserved
        case -1: self = .locked
        default: self = .unavailable
        }
    }

    var title: String {
        switch self {
        case .available: "可预约"
        case .reserved: "已被预约"
        case .locked: "未开放"
        case .unavailable: "不可约"
        }
    }
}

struct CommunityVenueSlot: Hashable, Sendable {
    /// Original position in the school's 48-slot day, including for offset interview sessions.
    let index: Int
    let label: String
    let status: CommunitySlotStatus
    let startsAt: Date
    var isFree: Bool { status == .available }

    func isUpcoming(for venue: CommunityVenue, at now: Date) -> Bool {
        startsAt > now && (!venue.isInterview || startsAt.timeIntervalSince(now) >= 7200)
    }
    func canBook(for venue: CommunityVenue, at now: Date) -> Bool {
        venue.isOpen && (0..<48).contains(index) && isFree && isUpcoming(for: venue, at: now)
    }
}

private final class CommunityNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Only the anonymous read endpoints used by the school's own directory and timetable.
/// This client has no cookie jar, credentials, booking method or access to the user's WeCom session.
enum CommunityVenueService {
    private struct Envelope<T: Decodable>: Decodable {
        let status: Int
        let data: T?
    }
    private struct Page: Decodable {
        let list: [Row]
        let total: Int
    }
    private struct Row: Decodable {
        let id: Int
        let campus: String
        let community: String
        let name: String
        let description: String?
        let status: Bool?
        let type: VenueType?
    }
    private struct VenueType: Decodable {
        let name: String?
        let availableTimePeriod: UInt64?
        let samePersonMaxReservationPerDay: Int?
        let lastReservationDayBeforeAppointment: Int?
        let timeOffsetMinutes: Int?
    }
    private struct Day: Decodable {
        let date: String
        let times: [Int]
        let timeOffsetMinutes: Int?
    }
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config, delegate: CommunityNoRedirects(), delegateQueue: nil)
    }()
    private static func get(_ path: String, query: [URLQueryItem]) async throws -> Data {
        var url = URLComponents()
        url.scheme = "http"
        url.host = "swzx.szu.edu.cn"
        url.path = "/venue-api/booth/" + path
        url.queryItems = query
        guard let endpoint = url.url else { throw URLError(.badURL) }
        var request = URLRequest(url: endpoint)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              bytes.count < 4_000_000 else { throw URLError(.badServerResponse) }
        return bytes
    }
    static func directory() async throws -> [CommunityVenue] {
        try decodeDirectory(await get("list", query: [.init(name: "current", value: "1"), .init(name: "pageSize", value: "9999")]))
    }

    static func decodeDirectory(_ bytes: Data) throws -> [CommunityVenue] {
        let result = try JSONDecoder().decode(Envelope<Page>.self, from: bytes)
        guard result.status == 200, let page = result.data, page.list.count == page.total,
              Set(page.list.map(\.id)).count == page.list.count else { throw URLError(.cannotParseResponse) }
        return try page.list.map { row in
            guard row.id > 0, !row.name.isEmpty, !row.community.isEmpty, !row.campus.isEmpty else { throw URLError(.cannotParseResponse) }
            return CommunityVenue(id: row.id, name: row.name, campus: row.campus, community: row.community,
                                  typeName: row.type?.name ?? "其他空间", isOpen: row.status == true,
                                  venueDescription: row.description, openingMask: row.type?.availableTimePeriod, advanceDays: row.type?.lastReservationDayBeforeAppointment,
                                  offsetMinutes: row.type?.timeOffsetMinutes ?? 0, samePersonMaxReservationPerDay: row.type?.samePersonMaxReservationPerDay)
        }
    }
    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private static func isoDate(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
    private static func window(_ venue: CommunityVenue, now: Date) throws -> [String: Date] {
        guard let n = venue.advanceDays, (1...31).contains(n), let bits = venue.openingMask, bits < (1 << 48)
        else { throw URLError(.cannotParseResponse) }
        let cal = calendar
        let today = cal.startOfDay(for: now)
        return Dictionary(uniqueKeysWithValues: (0..<n).map {
            let date = cal.date(byAdding: .day, value: $0, to: today)!
            return (isoDate(date), date)
        })
    }
    static func days(for venue: CommunityVenue) async throws -> [CommunityVenueDay] {
        guard venue.isOpen, venue.id > 0 else { return [] }
        let now = Date()
        let dates = try window(venue, now: now).keys.sorted()
        let data = try await get("\(venue.id)/available-time", query: [
            .init(name: "startDate", value: dates.first), .init(name: "endDate", value: dates.last)
        ])
        return try decodeDays(data, for: venue, now: now)
    }

    static func decodeDays(_ bytes: Data, for venue: CommunityVenue, now: Date) throws -> [CommunityVenueDay] {
        let response = try JSONDecoder().decode(Envelope<[Day]>.self, from: bytes)
        guard response.status == 200, let rows = response.data else { throw URLError(.cannotParseResponse) }
        guard venue.isOpen else { return [] }
        let dates = try window(venue, now: now)
        let mask = venue.openingMask!
        var seen = Set<String>()
        let isInterview = venue.isInterview
        return try rows.compactMap { row -> CommunityVenueDay? in
            guard let day = dates[row.date] else { return nil }
            let offset = row.timeOffsetMinutes ?? venue.offsetMinutes
            guard seen.insert(row.date).inserted, row.times.count == 48, (-30...30).contains(offset)
            else { throw URLError(.cannotParseResponse) }
            func hhmm(_ minute: Int) -> String {
                let m = (minute + 1440) % 1440
                return String(format: "%02d:%02d", m / 60, m % 60)
            }
            let slots: [CommunityVenueSlot] = (0..<48).compactMap { index in
                guard mask & (1 << index) != 0 else { return nil }
                let minute = index * 30 + offset
                let start = day.addingTimeInterval(Double(minute * 60))
                guard start > now, !isInterview || start.timeIntervalSince(now) >= 7200 else { return nil }
                let before = minute < 0 ? "前日 " : ""
                let after = minute + 30 >= 1440 ? "次日 " : ""
                return .init(index: index, label: before + hhmm(minute) + "–" + after + hhmm(minute + 30),
                             status: .init(schoolValue: row.times[index]), startsAt: start)
            }
            return CommunityVenueDay(date: row.date, slots: slots)
        }.sorted { $0.date < $1.date }
    }
}
