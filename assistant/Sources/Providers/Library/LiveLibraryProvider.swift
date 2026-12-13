import Foundation

/// Live SZU Library IC provider (`/ic-web/...`) supporting campus intranet direct access
/// (`http://172.31.3.96:81`) and off-campus EZProxy (`http://p81-172.31.3.96.ezproxy.lib.szu.edu.cn`).
/// Uses local Keychain token + synced `WKWebView` cookies; never sends credentials off-device.
public final class LiveLibraryProvider: LibraryProviderProtocol, Sendable {
    public let sourceKind: DataSourceKind = .live

    private let now: @Sendable () -> Date
    private let session: URLSession
    private let tokenReader: @Sendable () async -> String?
    private let accNoReader: @Sendable () async -> Int?
    private let accNoSaver: @Sendable (Int) async -> Void
    private let useOffCampusProxyResolver: @Sendable () async -> Bool
    private let cookieHeaderProvider: @Sendable (URL) async -> String?

    public static let campusBaseURL = "http://172.31.3.96:81"
    public static let ezproxyBaseURL = "http://p81-172.31.3.96.ezproxy.lib.szu.edu.cn"

    public init(
        session: URLSession = .shared,
        now: @escaping @Sendable () -> Date = { Date() },
        tokenReader: @escaping @Sendable () async -> String?,
        accNoReader: @escaping @Sendable () async -> Int? = { nil },
        accNoSaver: @escaping @Sendable (Int) async -> Void = { _ in },
        useOffCampusProxyResolver: @escaping @Sendable () async -> Bool,
        cookieHeaderProvider: @escaping @Sendable (URL) async -> String? = { url in
            await WKCookieSync.cookieHeader(for: url)
        }
    ) {
        self.now = now
        self.session = session
        self.tokenReader = tokenReader
        self.accNoReader = accNoReader
        self.accNoSaver = accNoSaver
        self.useOffCampusProxyResolver = useOffCampusProxyResolver
        self.cookieHeaderProvider = cookieHeaderProvider
    }

    /// A transport or format error gives no evidence that the saved session expired.
    public func verifySession() async -> SessionAuthStatus? {
        let useProxy = await useOffCampusProxyResolver()
        let baseURL = useProxy ? Self.ezproxyBaseURL : Self.campusBaseURL
        guard let url = URL(string: "\(baseURL)/ic-web/auth/userInfo") else {
            return nil
        }
        do {
            let envelope: ICApiEnvelope<ICUserInfoDTO> = try await performRequest(url: url, method: "GET", body: nil, useProxy: useProxy)
            if envelope.code == 0, let user = envelope.data,
               (user.accNo ?? 0) > 0 || user.trueName?.isEmpty == false || user.logonName?.isEmpty == false {
                if let accNo = user.accNo, accNo > 0 {
                    await accNoSaver(accNo)
                }
                let hint = user.trueName?.isEmpty == false ? user.trueName : user.logonName
                return .signedIn(accountHint: hint)
            }
            if envelope.code == 300 {
                let hasToken = await tokenReader() != nil
                return hasToken ? .expired : .notSignedIn
            }
            return nil
        } catch ProviderError.authExpired {
            return (await tokenReader()) != nil ? .expired : .notSignedIn
        } catch {
            return nil
        }
    }

    public func fetchSchedule(campus: Campus, date: Date, categoryId: Int?) async throws -> LibraryScheduleSnapshot {
        let useProxy = await useOffCampusProxyResolver()
        let baseURL = useProxy ? Self.ezproxyBaseURL : Self.campusBaseURL

        let categories = try await fetchRoomCategories(campus: campus, baseURL: baseURL, useProxy: useProxy)
        guard !categories.isEmpty else {
            throw ProviderError.serverError(code: nil, message: "未获取到 \(campus.displayName) 空间目录")
        }

        let targetCategories: [LibraryRoomCategory]
        if let categoryId, let exact = categories.first(where: { $0.id == categoryId }) {
            targetCategories = [exact]
        } else if categoryId != nil {
            throw ProviderError.parseError("这个空间分类已调整，请重新选择")
        } else {
            targetCategories = categories
        }

        let dateParam = SZUDateFormatting.compactYMDString(from: date)
        var allCabins: [LibraryCabin] = []

        for category in targetCategories {
            guard var components = URLComponents(string: "\(baseURL)/ic-web/reserve") else { continue }
            components.queryItems = [
                URLQueryItem(name: "sysKind", value: "1"),
                URLQueryItem(name: "resvDates", value: dateParam),
                URLQueryItem(name: "labIds", value: String(category.id)),
                URLQueryItem(name: "kindId", value: ""),
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "pageSize", value: "50"),
            ]
            guard let reserveURL = components.url else { continue }

            let envelope: ICApiEnvelope<[ICReserveDeviceDTO]> = try await performRequest(
                url: reserveURL,
                method: "GET",
                body: nil,
                useProxy: useProxy
            )
            try validateEnvelopeCode(envelope.code, message: envelope.message)

            let devices = envelope.data ?? []
            let cabins = devices.map { dto in
                let slots = LibrarySlotBuilder.buildSlots(
                    devId: dto.devId,
                    openTimes: dto.openTimes,
                    fallbackOpenStart: dto.openStart,
                    fallbackOpenEnd: dto.openEnd,
                    reservations: dto.resvInfo,
                    resvRule: dto.resvRule,
                    onlyView: dto.onlyView ?? false,
                    targetDate: date, now: now()
                )
                let capacity = LibraryCapacityGroup.infer(
                    minUser: dto.minUser,
                    maxUser: dto.maxUser,
                    name: dto.devName,
                    kindName: dto.kindName ?? dto.labName
                )
                return LibraryCabin(
                    id: String(dto.devId),
                    name: dto.devName,
                    floor: category.floor,
                    categoryId: category.id,
                    categoryName: dto.labName ?? category.name,
                    campus: campus,
                    spaceType: category.spaceType,
                    capacityGroup: capacity,
                    slots: slots,
                    minimumParticipants: dto.minUser,
                    minResvMinutes: max(15, dto.resvRule?.minResvTime ?? 30),
                    maxResvMinutes: max(30, dto.resvRule?.maxResvTime ?? 180)
                )
            }
            allCabins.append(contentsOf: cabins)
        }

        // Put cabins with available slots first, then natural numeric sort (`1号舱, 2号舱 ... 10号舱`)
        allCabins.sort { lhs, rhs in
            if (lhs.availableCount > 0) != (rhs.availableCount > 0) {
                return lhs.availableCount > 0
            }
            if lhs.categoryId != rhs.categoryId {
                return lhs.categoryId < rhs.categoryId
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        return LibraryScheduleSnapshot(
            campus: campus,
            date: date,
            categories: categories,
            cabins: allCabins,
            isMockData: false
        )
    }

    public func fetchMyReservations() async throws -> [MyReservationItem] {
        let useProxy = await useOffCampusProxyResolver()
        let baseURL = useProxy ? Self.ezproxyBaseURL : Self.campusBaseURL

        let calendar = CommunityScheduleClock.calendar
        let today = calendar.startOfDay(for: now())
        let beginDate = calendar.date(byAdding: .day, value: -3, to: today) ?? today
        let endDate = calendar.date(byAdding: .day, value: 14, to: today) ?? today

        guard var components = URLComponents(string: "\(baseURL)/ic-web/reserve/resvInfo") else {
            throw ProviderError.parseError("预约记录地址无效")
        }
        let filters = [
            URLQueryItem(name: "beginDate", value: SZUDateFormatting.ymdString(from: beginDate)),
            URLQueryItem(name: "endDate", value: SZUDateFormatting.ymdString(from: endDate)),
            URLQueryItem(name: "orderKey", value: "gmt_create"),
            URLQueryItem(name: "orderModel", value: "desc"),
        ]
        let expectedAccount = await accNoReader()
        var pages = ReservationHistoryPages(pageSize: 20)
        var rows: [(String, ICMyReservationDTO)] = []
        while true {
            try Task.checkCancellation()
            components.queryItems = filters + [
                URLQueryItem(name: "page", value: String(pages.number)),
                URLQueryItem(name: "pageNum", value: String(pages.pageSize)),
            ]
            guard let url = components.url else { throw ProviderError.parseError("预约记录 URL 无效") }
            let envelope: ICApiEnvelope<[ICMyReservationDTO]> = try await performRequest(
                url: url, method: "GET", body: nil, useProxy: useProxy)
            try validateEnvelopeCode(envelope.code, message: envelope.message)
            guard let page = envelope.data else {
                throw ProviderError.parseError("图书馆未返回预约列表，已保留上次记录")
            }
            let ids = page.map { row -> String in
                if let id = row.uuid?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty { return id }
                return row.resvId.map { "lib-\($0)" } ?? ""
            }
            let complete = try pages.isComplete(ids: ids, total: envelope.count)
            rows.append(contentsOf: zip(ids, page))
            if complete { break }
        }
        let officialProfileURL = URL(string: "\(baseURL)/#/ic/userinfo") ?? LibraryCabin.officialEntryURL
        return rows.map { id, dto in
            let dev = dto.resvDevInfoList?.first
            let title = dev?.devName ?? dev?.roomName ?? "图书馆空间"
            let location = [dev?.labName, dev?.roomName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")

            let dateText: String
            let timeRange: String
            if let start = dto.resvBeginTime?.date, let end = dto.resvEndTime?.date {
                dateText = SZUDateFormatting.ymdString(from: start)
                timeRange = "\(Self.hhmm(from: start))-\(Self.hhmm(from: end))"
            } else {
                dateText = "日期未知"
                timeRange = "--:--"
            }

            let mismatch = (expectedAccount ?? 0) > 0 && (dto.appAccNo?.number ?? 0) > 0 && dto.appAccNo?.number != expectedAccount
            let status: ReservationRecordStatus = mismatch ? .unverified : Self.mapReservationStatus(dto.resvStatus ?? 0)
            return MyReservationItem(
                id: id,
                system: .library,
                title: title,
                location: location.isEmpty ? "深圳大学图书馆" : location,
                dateText: dateText,
                timeRange: timeRange,
                status: status,
                priceText: nil,
                ownerMismatch: mismatch,
                bookingResourceID: (expectedAccount ?? 0) > 0 && dto.appAccNo?.number == expectedAccount &&
                    (status == .upcoming || status == .active)
                    ? dev?.devId.map(String.init) : nil,
                officialURL: officialProfileURL,
                isMockData: false
            )
        }
    }

    /// Directly submits a Library reservation via verified `POST /ic-web/reserve`.
    /// Must ONLY be invoked after explicit user confirmation.
    public func submitReservation(_ request: LibraryBookingRequest) async throws -> BookingSubmitResult {
        let useProxy = await useOffCampusProxyResolver()
        let baseURL = useProxy ? Self.ezproxyBaseURL : Self.campusBaseURL

        // Ensure we have `accNo` from local session or `/ic-web/auth/userInfo`
        let accNo: Int
        if let cachedAccNo = await accNoReader(), cachedAccNo > 0 {
            accNo = cachedAccNo
        } else {
            guard let userInfoURL = URL(string: "\(baseURL)/ic-web/auth/userInfo") else {
                throw ProviderError.authExpired("请先登录图书馆")
            }
            let userEnvelope: ICApiEnvelope<ICUserInfoDTO> = try await performRequest(
                url: userInfoURL,
                method: "GET",
                body: nil,
                useProxy: useProxy
            )
            try validateEnvelopeCode(userEnvelope.code, message: userEnvelope.message)
            guard let fetchedAccNo = userEnvelope.data?.accNo, fetchedAccNo > 0 else {
                throw ProviderError.authExpired("未能读取账号编号，请重新登录图书馆")
            }
            await accNoSaver(fetchedAccNo)
            accNo = fetchedAccNo
        }

        let dateStr = SZUDateFormatting.ymdString(from: request.date)
        let payload = ICSubmitReserveBody(
            sysKind: 1,
            appAccNo: accNo,
            memberKind: 1,
            resvBeginTime: "\(dateStr) \(request.startTime):00",
            resvEndTime: "\(dateStr) \(request.endTime):00",
            testName: "",
            resvKind: 2,
            resvProperty: 0,
            appUrl: "",
            resvMember: [accNo],
            resvDev: [request.devId],
            memo: "",
            captcha: "",
            addServices: []
        )

        guard let submitURL = URL(string: "\(baseURL)/ic-web/reserve") else {
            throw ProviderError.parseError("提交地址无效")
        }
        let bodyData = try JSONEncoder().encode(payload)
        let envelope: ICApiEnvelope<ICEmptyDataDTO> = try await BookingReceiptError.read {
            try await performRequest(url: submitURL, method: "POST", body: bodyData, useProxy: useProxy)
        }
        try validateEnvelopeCode(envelope.code, message: envelope.message)

        let profileURL = URL(string: "\(baseURL)/#/ic/userinfo")
        let serverMsg = (envelope.message?.isEmpty == false) ? envelope.message! : "预约成功"
        return BookingSubmitResult(
            message: "\(serverMsg)：\(request.cabinName)（\(dateStr) \(request.startTime)-\(request.endTime)）",
            requiresPayment: false,
            followUpURL: profileURL
        )
    }

    private func fetchRoomCategories(campus: Campus, baseURL: String, useProxy: Bool) async throws -> [LibraryRoomCategory] {
        guard let url = URL(string: "\(baseURL)/ic-web/roomMenu") else {
            throw ProviderError.parseError("图书馆目录地址无效")
        }
        let envelope: ICApiEnvelope<[ICRoomMenuCampusDTO]> = try await performRequest(
            url: url,
            method: "GET",
            body: nil,
            useProxy: useProxy
        )
        try validateEnvelopeCode(envelope.code, message: envelope.message)

        let campuses = envelope.data ?? []
        let matchedCampus = campuses.first(where: { $0.id == campus.libraryCampusId })
            ?? campuses.first(where: { $0.name.contains(campus.displayName.prefix(2)) })

        return (matchedCampus?.children ?? []).map { child in
            LibraryRoomCategory(
                id: child.id,
                name: child.name,
                floor: LibraryCategoryMetadata.inferFloor(from: child.name),
                campus: campus,
                spaceType: LibraryCategoryMetadata.inferSpaceType(from: child.name)
            )
        }
    }

    private func performRequest<T: Decodable & Sendable>(
        url: URL,
        method: String,
        body: Data?,
        useProxy: Bool
    ) async throws -> T {
        let page = CampusWebPage.library(proxy: useProxy, api: true)
        guard page.allows(url) else { throw ProviderError.parseError("图书馆接口地址无效") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 12
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "lan")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        if let body {
            request.httpBody = body
            request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        }

        if let token = await tokenReader(), !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "token")
        }
        if let cookieHeader = await cookieHeaderProvider(url), !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: CampusRedirectPolicy.stop)
        } catch let urlError as URLError {
            if urlError.code == .notConnectedToInternet {
                throw ProviderError.networkUnavailable("网络已断开")
            }
            if !useProxy {
                throw ProviderError.campusNetworkRequired("暂时连不上图书馆，请检查校园网后重试")
            }
            throw ProviderError.serverError(code: String(urlError.errorCode), message: "代理连接失败")
        }

        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.serverError(code: nil, message: "服务器响应无效")
        }

        guard page.allows(http.url), !(300..<400).contains(http.statusCode) else {
            throw ProviderError.campusNetworkRequired("图书馆接口被重定向，请检查校园网或代理")
        }
        if http.statusCode == 401 {
            throw ProviderError.authExpired("需要重新登录图书馆")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.serverError(code: String(http.statusCode), message: "接口异常（HTTP \(http.statusCode)）")
        }

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ProviderError.parseError("数据解析失败")
        }
    }

    private func validateEnvelopeCode(_ code: Int, message: String?) throws {
        if code == 0 { return }
        if code == 300 {
            throw ProviderError.authExpired("需要登录图书馆")
        }
        throw ProviderError.serverError(
            code: String(code),
            message: message?.isEmpty == false ? message! : "接口异常（\(code)）"
        )
    }

    private static func mapReservationStatus(_ statusMask: Int) -> ReservationRecordStatus {
        guard statusMask > 0 else { return .unverified }
        if (statusMask & 128) > 0 { return .completed }
        if (statusMask & 4) > 0 { return .active }
        if (statusMask & 2) > 0 || (statusMask & 256) > 0 || (statusMask & 1024) > 0 { return .upcoming }
        return .unverified
    }

    private static func hhmm(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

private struct ICSubmitReserveBody: Encodable {
    let sysKind: Int
    let appAccNo: Int
    let memberKind: Int
    let resvBeginTime: String
    let resvEndTime: String
    let testName: String
    let resvKind: Int
    let resvProperty: Int
    let appUrl: String
    let resvMember: [Int]
    let resvDev: [Int]
    let memo: String
    let captcha: String
    let addServices: [String]
}

private struct ICEmptyDataDTO: Decodable, Sendable {
    init(from decoder: Decoder) throws {}
}
