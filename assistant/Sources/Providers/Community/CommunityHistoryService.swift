import Foundation
import WebKit

/// Read only the school's current-user and personal-history endpoints with the existing venue profile.
@MainActor
enum CommunityHistoryService {
    enum Failure: LocalizedError, Equatable {
        case signedOut, differentAccount, unavailable, invalidResponse

        var invalidatesHistory: Bool { self == .signedOut || self == .differentAccount }
        var errorDescription: String? {
            switch self {
            case .signedOut: "社区预约尚未登录，请打开学校预约记录重新连接。"
            case .differentAccount: "学校当前账号与社区预约账号不一致，请打开学校预约记录重新连接。"
            case .unavailable: "社区预约记录暂不可用，如有旧记录，仍显示上次同步结果。"
            case .invalidResponse: "学校返回的社区记录不完整或格式已变，如有旧记录，仍显示上次同步结果。"
            }
        }
    }

    private static let base = "http://swzx.szu.edu.cn/venue-api"
    static func fetch(profile: UUID, accounts: [String]) async throws -> [MyReservationItem] {
        guard !AppRuntime.isIsolated else { throw Failure.unavailable }
        guard accounts.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { throw Failure.signedOut }
        guard await WKWebsiteDataStore.allDataStoreIdentifiers.contains(profile) else { throw Failure.signedOut }
        let cookies = WKWebsiteDataStore(forIdentifier: profile).httpCookieStore
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try await read(accounts: accounts, cookies: { await cookies.allCookies() }, send: { request in
            try await session.data(for: request, delegate: CampusRedirectPolicy.stop)
        })
    }

    typealias Sender = @MainActor (URLRequest) async throws -> (Data, URLResponse)
    private struct Envelope<T: Decodable>: Decodable { let status: Int; let data: T? }
    private struct ResponseStatus: Decodable { let status: Int }
    private struct Identifier: Decodable {
        let value: String
        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let s = try? single.decode(String.self) { value = s.trimmingCharacters(in: .whitespacesAndNewlines) }
            else { value = String(try single.decode(Int64.self)) }
        }
    }
    private struct User: Decodable {
        let cardNo: Identifier?
        private enum CodingKeys: String, CodingKey { case cardNo }
        init(from decoder: Decoder) throws {
            let contents = try decoder.container(keyedBy: CodingKeys.self)
            guard contents.contains(.cardNo) else { throw Failure.invalidResponse }
            cardNo = try contents.decodeIfPresent(Identifier.self, forKey: .cardNo)
        }
    }
    private struct Page: Decodable { let total: Int?; let list: [Row] }
    private struct Row: Decodable {
        struct Booth: Decodable { let name: String?; let campus: String?; let community: String? }
        let id: Identifier
        let user: User?
        let booth: Booth?
        let status: Int?
        let date: String?, reservationStartTime: String?, reservationEndTime: String?
        let startDateTime: String?, endDateTime: String?
        let cancellationReason: String?, reviewStatus: String?, revokeReason: String?
    }

    /// Dependency injection keeps all tests off the network and out of real cookie stores.
    static func read(accounts: [String], now: Date = Date(), cookies: @MainActor () async -> [HTTPCookie],
                     send: Sender) async throws -> [MyReservationItem] {
        let expected = Set(accounts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !expected.isEmpty else { throw Failure.signedOut }
        func get<T: Decodable>(_ url: URL, as type: T.Type) async throws -> T {
            try Task.checkCancellation()
            let allowed = await cookies().filter { CookieBridge.matches(cookie: $0, url: url) }
                .sorted { $0.path.count > $1.path.count }
            guard !allowed.isEmpty else { throw Failure.signedOut }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(allowed.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
            let bytes: Data, response: URLResponse
            do { (bytes, response) = try await send(request) }
            catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation(); throw Failure.unavailable }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.unavailable }
            if http.statusCode == 401 { throw Failure.signedOut }
            guard http.statusCode == 200, bytes.count <= 4_000_000 else { throw Failure.unavailable }
            let decoder = JSONDecoder()
            guard let code = try? decoder.decode(ResponseStatus.self, from: bytes).status else { throw Failure.invalidResponse }
            if code == 401 { throw Failure.signedOut }
            guard code == 200 else { throw Failure.unavailable }
            guard let data = try? decoder.decode(Envelope<T>.self, from: bytes).data else { throw Failure.invalidResponse }
            return data
        }
        func currentCard() async throws -> String {
            let identity = try await get(URL(string: base + "/user/current")!, as: User.self)
            guard let card = identity.cardNo?.value, !card.isEmpty else { throw Failure.signedOut }
            guard expected.contains(card) else { throw Failure.differentAccount }
            return card
        }

        let card = try await currentCard()
        var results = [MyReservationItem](), identifiers = Set<String>(), page = 1
        var total: Int?
        while true {
            let url = URL(string: base + "/boothReservation/my?current=\(page)&pageSize=30")!
            let data = try await get(url, as: Page.self)
            guard data.list.count <= 30, data.total.map({ $0 >= 0 }) ?? true,
                  page == 1 || data.total == total else { throw Failure.invalidResponse }
            total = data.total
            for row in data.list {
                guard let owner = row.user?.cardNo?.value, !owner.isEmpty else { throw Failure.invalidResponse }
                guard owner == card else { throw Failure.differentAccount }
                let id = row.id.value
                guard !id.isEmpty, identifiers.insert(id).inserted else { throw Failure.invalidResponse }
                if let item = try item(row, now: now) { results.append(item) }
            }
            if let total {
                guard identifiers.count <= total else { throw Failure.invalidResponse }
                if identifiers.count == total { break }
                guard data.list.count == 30 else { throw Failure.invalidResponse }
            } else if data.list.count < 30 { break }
            page += 1
        }
        guard try await currentCard() == card else { throw Failure.differentAccount }
        return results
    }

    private static let zone = TimeZone(identifier: "Asia/Shanghai")!
    private static var formatters: [String: DateFormatter] = [:]
    private static func formatter(_ pattern: String) -> DateFormatter {
        if let formatter = formatters[pattern] { return formatter }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = zone; f.dateFormat = pattern; f.isLenient = false
        formatters[pattern] = f
        return f
    }

    private static func stamp(_ text: String) throws -> Date {
        let value = text.replacingOccurrences(of: " ", with: "T")
        if value.hasSuffix("Z") || value.suffix(6).contains("+") || (value.count >= 22 && value.suffix(6).contains("-")) {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: value) { return date }
            iso.formatOptions = [.withInternetDateTime]
            if let date = iso.date(from: value) { return date }
            throw Failure.invalidResponse
        }
        let parts = value.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 1 || (!parts[1].isEmpty && parts[1].allSatisfy(\.isNumber)) else { throw Failure.invalidResponse }
        let whole = String(parts[0])
        let f = formatter(whole.count == 16 ? "yyyy-MM-dd'T'HH:mm" : "yyyy-MM-dd'T'HH:mm:ss")
        guard let date = f.date(from: whole), f.string(from: date) == whole else { throw Failure.invalidResponse }
        return date
    }

    private static func item(_ row: Row, now: Date) throws -> MyReservationItem? {
        guard let raw = row.status, (0...3).contains(raw) else { return nil }
        let title = row.booth?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { throw Failure.invalidResponse }
        let localDay = formatter("yyyy-MM-dd"), localTime = formatter("HH:mm")
        let start: Date, end: Date
        if let value = row.startDateTime { start = try stamp(value) }
        else {
            guard let day = row.date, let time = row.reservationStartTime else { throw Failure.invalidResponse }
            start = try stamp(day + "T" + time)
        }
        if let value = row.endDateTime { end = try stamp(value) }
        else {
            guard let time = row.reservationEndTime else { throw Failure.invalidResponse }
            let startDay = row.date ?? localDay.string(from: start)
            let isMidnight = ["24:00", "24:00:00"].contains(time)
            let onDay = try stamp(startDay + "T" + (isMidnight ? "00:00" : time))
            end = (isMidnight || onDay <= start) ? onDay.addingTimeInterval(86400) : onDay
        }
        guard end > start, end.timeIntervalSince(start) < 86400 else { throw Failure.invalidResponse }
        let status: ReservationRecordStatus
        if raw == 1 { status = .cancelled }
        else if raw >= 2 { status = .completed }
        else if let reason = row.cancellationReason, !reason.isEmpty {
            guard ["MATERIAL_REJECTED", "MATERIAL_BANNED", "NO_SHOW_BANNED"].contains(reason) else { return nil }
            status = .cancelled
        } else if row.reviewStatus == "REJECTED" && (row.revokeReason ?? "").isEmpty { return nil }
        else { status = now >= end ? .completed : (now >= start ? .active : .upcoming) }
        let location = [row.booth?.campus, row.booth?.community].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return MyReservationItem(id: row.id.value, system: .community, title: title, location: location,
                                 dateText: localDay.string(from: start),
                                 timeRange: localTime.string(from: start) + "-" + localTime.string(from: end),
                                 status: status, officialURL: CommunityPortalDestination.history.url, isMockData: false)
    }
}
