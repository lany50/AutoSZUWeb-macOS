import Foundation

/// Live SZU Sports Venue provider (`https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/`).
/// Uses efficient Time-First -> Court-Grid loading: fetches the day's time list (`getTimeList.do`)
/// and queries `getOpeningRoom.do` ONLY for the active time slot (fast, polite, natural numeric sort).
public final class LiveSportsProvider: SportsProviderProtocol, Sendable {
    public let sourceKind: DataSourceKind = .live

    private let session: URLSession
    private let identityReader: @Sendable () async -> SportsUserIdentity?
    private let cookieHeaderProvider: @Sendable (URL) async -> String?

    public static let baseURL = "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/"

    public init(
        session: URLSession = .shared,
        identityReader: @escaping @Sendable () async -> SportsUserIdentity?,
        cookieHeaderProvider: @escaping @Sendable (URL) async -> String? = { url in
            await WKCookieSync.cookieHeader(for: url)
        }
    ) {
        self.session = session
        self.identityReader = identityReader
        self.cookieHeaderProvider = cookieHeaderProvider
    }

    /// Reads ehall internal refund pool balance (`getSelfMoney.do` -> `ZJE`).
    /// Note: SZU school sports funding is handled by the external payment gateway (`#jingfeiForm`).
    public func fetchRefundBalance() async throws -> String {
        let url = try endpointURL("modules/myBooking/getSelfMoney.do")
        let data = try await performFormPOST(url: url, params: [:])
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.parseError("余额数据解析失败")
        }
        guard let value = Self.parseRefundBalance(from: root) else { throw ProviderError.parseError("未取得场馆退款余额") }
        return value
    }

    public func fetchSchedule(
        campus: Campus,
        date: Date,
        sportType: String?,
        bookingMode: SportsBookingMode,
        selectedTimeRange: String?
    ) async throws -> SportsScheduleSnapshot {
        // 1. Fetch base metadata (`getSportVenueData.do`) & official open dates (`getRqList.do`)
        let metaURL = try endpointURL("sportVenue/getSportVenueData.do")
        let metaData = try await performFormPOST(url: metaURL, params: [:])
        guard let metaObj = try JSONSerialization.jsonObject(with: metaData) as? [String: Any] else {
            throw ProviderError.parseError("场馆目录解析失败")
        }
        if let code = Self.stringValue(metaObj["code"]), code == "-1" {
            let msg = Self.stringValue(metaObj["msg"]) ?? "场馆数据暂时不可用"
            throw ProviderError.serverError(code: code, message: msg)
        }

        let rqURL = try endpointURL("sportVenue/getRqList.do")
        let rqData = try await performFormPOST(url: rqURL, params: [:])
        let availableDates = (try? JSONSerialization.jsonObject(with: rqData) as? [String]) ?? []

        let refundBalance = try? await fetchRefundBalance()

        // 2. Match campus record
        let campusList = metaObj["campusList"] as? [[String: Any]] ?? []
        let matchedCampus = campusList.first { item in
            let name = Self.stringValue(item["XQDM_DISPLAY"]) ?? Self.stringValue(item["XQMC"]) ?? Self.stringValue(item["NAME"]) ?? ""
            return name.contains(campus.displayName.prefix(2))
        }
        guard let matchedCampus else { throw ProviderError.parseError("目录中未找到所选校区") }
        let campusCode = Self.stringValue(matchedCampus["XQDM"]) ?? (campus == .yuehai ? "1" : "2")

        // 3. Filter sports (`xmList`) available for this campus
        let allSports = metaObj["xmList"] as? [[String: Any]] ?? []
        let campusSports = allSports.filter { item in
            let xqdm = Self.stringValue(item["XQDM"]) ?? ""
            return xqdm.isEmpty || xqdm.contains(campusCode)
        }
        let sportNames = campusSports.compactMap { Self.sportName(from: $0) }
        guard !campusSports.isEmpty else {
            return SportsScheduleSnapshot(
                campus: campus,
                date: date,
                availableDates: availableDates,
                sportTypes: [],
                activeSportType: "",
                timeSlots: [],
                selectedTimeRange: nil,
                venues: [],
                slots: [],
                refundBalanceText: refundBalance,
                isMockData: false
            )
        }

        let chosenSportObj: [String: Any]
        if let requested = sportType, requested != "全部",
           let exact = campusSports.first(where: { Self.sportName(from: $0) == requested }) {
            chosenSportObj = exact
        } else if let badminton = campusSports.first(where: { (Self.sportName(from: $0) ?? "").contains("羽毛球") }) {
            chosenSportObj = badminton
        } else {
            chosenSportObj = campusSports[0]
        }

        let activeSportName = Self.sportName(from: chosenSportObj) ?? "运动项目"
        let sportCode = Self.stringValue(chosenSportObj["XMDM"]) ?? ""
        let dcfs = Self.stringValue(chosenSportObj["DCFS"]) ?? "1.0"
        let effectiveMode: SportsBookingMode = {
            if dcfs.contains(bookingMode.rawValue) { return bookingMode }
            if dcfs.contains("1.0") { return .package }
            return .dismissal
        }()

        // Build venue lookup from packageVenueList / dismissalVenueList / venueList
        let venueKey = effectiveMode == .package ? "packageVenueList" : "dismissalVenueList"
        let rawVenues = (metaObj[venueKey] as? [[String: Any]]) ?? (metaObj["venueList"] as? [[String: Any]]) ?? []
        let filteredVenues = rawVenues.filter { item in
            let ssxq = Self.stringValue(item["SSXQ"]) ?? ""
            let xm = Self.stringValue(item["XM"]) ?? ""
            return (ssxq.isEmpty || ssxq == campusCode) && (xm.isEmpty || xm.contains(sportCode))
        }
        var venueNameByCode: [String: String] = [:]
        var venueNames: [String] = []
        for v in filteredVenues {
            if let code = Self.stringValue(v["CGBM"]), let name = Self.stringValue(v["CGMC"]), !name.isEmpty {
                venueNameByCode[code] = name
                if !venueNames.contains(name) { venueNames.append(name) }
            }
        }

        // Resolve target date against official available dates
        let requestedDateText = SZUDateFormatting.ymdString(from: date)
        let dateText: String = (!availableDates.isEmpty && !availableDates.contains(requestedDateText))
            ? availableDates[0]
            : requestedDateText

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = CommunityScheduleClock.calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        guard let effectiveDate = formatter.date(from: dateText) else {
            throw ProviderError.parseError("官网返回的预约日期无效")
        }

        // 4. Fetch ALL time windows of the day (`getTimeList.do`)
        let timeURL = try endpointURL("sportVenue/getTimeList.do")
        let timeData = try await performFormPOST(url: timeURL, params: [
            "XQ": campusCode,
            "YYRQ": dateText,
            "YYLX": effectiveMode.rawValue,
            "XMDM": sportCode,
        ])
        guard let rawTimeItems = try JSONSerialization.jsonObject(with: timeData) as? [[String: Any]] else { throw ProviderError.parseError("时段列表格式有误") }
        let timeSlots: [SportsTimeSlotOption] = rawTimeItems.compactMap { item in
            guard let code = Self.stringValue(item["CODE"]), !code.isEmpty else { return nil }
            return SportsTimeSlotOption(code: code, isDisabled: Self.boolValue(item["disabled"]))
        }

        // 5. Select active time slot: honor user selection if valid & enabled, else pick first available
        let activeTimeSlot: SportsTimeSlotOption? = {
            if let requested = selectedTimeRange,
               let match = timeSlots.first(where: { $0.code == requested && !$0.isDisabled }) {
                return match
            }
            return timeSlots.first(where: { !$0.isDisabled })
        }()

        // 6. Query courts ONLY for the selected time slot (1 single fast request!)
        var resultSlots: [SportsVenueSlot] = []
        if let activeTimeSlot {
            let parts = activeTimeSlot.code.split(separator: "-").map(String.init)
            if parts.count == 2 {
                let roomURL = try endpointURL("modules/sportVenue/getOpeningRoom.do")
                let roomData = try await performFormPOST(url: roomURL, params: [
                    "XMDM": sportCode,
                    "YYRQ": dateText,
                    "YYLX": effectiveMode.rawValue,
                    "KSSJ": parts[0],
                    "JSSJ": parts[1],
                    "XQDM": campusCode,
                ])

                if let roomObj = try JSONSerialization.jsonObject(with: roomData) as? [String: Any] {
                    let rows = Self.extractRows(from: roomObj, actionKey: "getOpeningRoom")
                    for row in rows {
                        let wid = Self.stringValue(row["WID"]) ?? ""
                        let cgbm = Self.stringValue(row["CGBM"]) ?? ""
                        let cqbm = Self.stringValue(row["CQBM"]) ?? ""
                        let xqdm = Self.stringValue(row["XQDM"]) ?? campusCode
                        let xmdm = Self.stringValue(row["XMDM"]) ?? sportCode
                        let venueName = Self.stringValue(row["CGMC"])
                            ?? Self.stringValue(row["CGBM_DISPLAY"])
                            ?? venueNameByCode[cgbm]
                            ?? activeSportName
                        let courtName = Self.stringValue(row["CDMC"])
                            ?? Self.stringValue(row["CDH"])
                            ?? Self.stringValue(row["CDMC_DISPLAY"])
                            ?? Self.stringValue(row["CQMC"])
                            ?? Self.stringValue(row["NAME"])
                            ?? "场地"
                        let rowDisabled = Self.boolValue(row["disabled"])
                        let price = Self.extractPriceText(from: row)

                        if !venueNames.contains(venueName) {
                            venueNames.append(venueName)
                        }

                        resultSlots.append(
                            SportsVenueSlot(
                                id: "\(wid.isEmpty ? venueName + courtName : wid)-\(dateText)-\(activeTimeSlot.code)",
                                campus: campus,
                                sportType: activeSportName,
                                venueName: venueName,
                                courtNumber: courtName,
                                bookingMode: effectiveMode,
                                dateText: dateText,
                                timeRange: activeTimeSlot.code,
                                status: rowDisabled ? .reserved : .available,
                                priceText: price,
                                campusCode: xqdm,
                                sportCode: xmdm,
                                venueCode: cgbm,
                                courtAreaCode: cqbm,
                                courtWID: wid
                            )
                        )
                    }
                }
            }
        }

        // Natural numeric sort (`1号机, 2号机, ..., 10号机`), available courts first
        resultSlots.sort { lhs, rhs in
            if lhs.status != rhs.status {
                return lhs.status == .available
            }
            if lhs.venueName != rhs.venueName {
                return lhs.venueName.localizedStandardCompare(rhs.venueName) == .orderedAscending
            }
            return lhs.courtNumber.localizedStandardCompare(rhs.courtNumber) == .orderedAscending
        }

        return SportsScheduleSnapshot(
            campus: campus,
            date: effectiveDate,
            availableDates: availableDates,
            sportTypes: sportNames,
            activeSportType: activeSportName,
            effectiveMode: effectiveMode,
            timeSlots: timeSlots,
            selectedTimeRange: activeTimeSlot?.code,
            venues: venueNames,
            slots: resultSlots,
            refundBalanceText: refundBalance,
            isMockData: false
        )
    }

    /// Both the order list and the independent payment check must see the same full set of IDs.
    static func orderRows(fetch: (Int, Int) async throws -> Data) async throws -> [[String: Any]] {
        let invalid = ProviderError.parseError("体育预约记录不完整，已保留上次同步结果。")
        var pages = ReservationHistoryPages(pageSize: 50)
        var rows: [[String: Any]] = []
        while true {
            try Task.checkCancellation()
            let data = try await fetch(pages.number, pages.pageSize)
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw invalid }
            let table = (root["datas"] as? [String: Any])?["myBookingInfo"] as? [String: Any] ?? root
            guard let page = table["rows"] as? [[String: Any]] else { throw invalid }
            var total: Int?
            if let raw = table["totalSize"] ?? table["total"] ?? table["totalCount"] {
                guard let value = stringValue(raw).flatMap(Int.init) else { throw invalid }
                total = value
            }
            let complete = try pages.isComplete(ids: page.map { stringValue($0["WID"]) ?? "" }, total: total)
            rows.append(contentsOf: page)
            if complete { return rows }
        }
    }

    static func submissionDate(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        if [10, 13].contains(text.count), text.allSatisfy(\.isNumber), let epoch = Double(text) {
            return Date(timeIntervalSince1970: text.count == 13 ? epoch / 1000 : epoch)
        }
        return FlexibleICTimestamp.parseDateString(text)
    }

    public func fetchMyReservations() async throws -> [MyReservationItem] {
        let expectedAccount = await identityReader()?.userId
        let url = try endpointURL("modules/myBooking/myBookingInfo.do")
        let rows = try await Self.orderRows { number, size in
            try await performFormPOST(url: url, params: ["pageNumber": String(number), "pageSize": String(size)])
        }
        return rows.map { row in
            let wid = Self.stringValue(row["WID"]) ?? ""
            let sportName = Self.stringValue(row["XMDM_DISPLAY"]) ?? Self.stringValue(row["XMMC"]) ?? "体育场馆"
            let venueName = Self.stringValue(row["CGDM_DISPLAY"]) ?? Self.stringValue(row["CGMC"]) ?? ""
            let courtName = Self.stringValue(row["CDMC"]) ?? Self.stringValue(row["CDWID_DISPLAY"]) ?? ""
            let dateText = Self.stringValue(row["YYRQ"]) ?? ""
            let timeRange = Self.stringValue(row["KYYSJD"]) ?? Self.stringValue(row["YYSJD"]) ?? Self.stringValue(row["YYSJ"]) ?? ""
            let price = Self.extractPriceText(from: row)
            let yyzt = Self.stringValue(row["YYZT"]) ?? ""
            let account = Self.stringValue(row["YYRGH"])
            let accountMatches = expectedAccount?.isEmpty == false && account == expectedAccount
            let mismatch = account?.isEmpty == false && expectedAccount?.isEmpty == false && !accountMatches
            let status: ReservationRecordStatus = {
                if mismatch { return .unverified }
                let state = SportsPaymentService.state(of: row)
                if state == .cancelled { return .cancelled }
                if yyzt == "CG_WC" { return .completed }
                if state == .unpaid { return .pendingPayment }
                return state == .paid ? .upcoming : .unverified
            }()

            let title = [sportName, courtName].filter { !$0.isEmpty }.joined(separator: " · ")
            return MyReservationItem(
                id: wid,
                system: .sports,
                title: title.isEmpty ? "体育场馆预约" : title,
                location: venueName.isEmpty ? "深大体育场馆" : venueName,
                dateText: dateText,
                timeRange: timeRange,
                status: status,
                priceText: price,
                paymentOrderID: status == .pendingPayment ? wid : nil,
                ownerMismatch: mismatch,
                submittedAt: Self.submissionDate(Self.stringValue(row["CJSJ"])),
                bookingResourceID: accountMatches && [.pendingPayment, .upcoming].contains(status)
                    ? Self.stringValue(row["CDWID"]) : nil,
                officialURL: SportsVenueSlot.myBookingURL,
                isMockData: false
            )
        }
    }

    public func submitReservation(slot: SportsVenueSlot) async throws -> BookingSubmitResult {
        guard slot.canDirectBook else {
            throw ProviderError.parseError("该场地缺少预约标识，请改用官网预约")
        }
        guard let identity = await identityReader(), !identity.userId.isEmpty else {
            throw ProviderError.authExpired("请重新登录体育场馆以获取学工号")
        }

        let timeParts = slot.timeRange.split(separator: "-").map(String.init)
        guard timeParts.count == 2 else {
            throw ProviderError.parseError("时段格式无效")
        }

        let params: [String: String] = [
            "DHID": "",
            "YYRGH": identity.userId,
            "YYRXM": identity.userName,
            "CYRS": slot.bookingMode == .dismissal ? "1" : "",
            "CQBM": slot.courtAreaCode,
            "CGDM": slot.venueCode,
            "CDWID": slot.courtWID,
            "XMDM": slot.sportCode,
            "XQWID": slot.campusCode,
            "KYYSJD": slot.timeRange,
            "YYRQ": slot.dateText,
            "YYLX": slot.bookingMode.rawValue,
            "YYKS": "\(slot.dateText) \(timeParts[0])",
            "YYJS": "\(slot.dateText) \(timeParts[1])",
            "PC_OR_PHONE": "pc",
        ]

        let url = try endpointURL("sportVenue/insertVenueBookingInfo.do")
        let data = try await BookingReceiptError.read { try await performFormPOST(url: url, params: params) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = Self.stringValue(root["code"]), !code.isEmpty else { throw BookingReceiptError.missing }
        if code == "0" {
            return BookingSubmitResult(
                message: "预约成功：\(slot.venueName) \(slot.courtNumber)（\(slot.dateText) \(slot.timeRange)）",
                requiresPayment: true,
                followUpURL: SportsVenueSlot.myBookingURL,
                sportsOrderWID: Self.stringValue((root["data"] as? [String: Any])?["WID"] ?? root["WID"])
            )
        }
        let msg = Self.stringValue(root["msg"]) ?? "预约未能提交（code \(code)）"
        throw ProviderError.serverError(code: code, message: msg)
    }

    // MARK: - HTTP & Parsing Helpers

    private func endpointURL(_ relative: String) throws -> URL {
        guard let url = URL(string: Self.baseURL + relative) else {
            throw ProviderError.parseError("体育场馆接口地址无效")
        }
        return url
    }

    private func performFormPOST(url: URL, params: [String: String]) async throws -> Data {
        guard CampusWebPage.sports.allows(url) else { throw ProviderError.parseError("体育场馆接口地址无效") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )

        if !params.isEmpty {
            var comps = URLComponents()
            comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpBody = comps.percentEncodedQuery?.data(using: .utf8)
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
            throw ProviderError.campusNetworkRequired("无法连接体育场馆服务")
        }

        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.serverError(code: nil, message: "体育场馆返回无效响应")
        }

        if (300..<400).contains(http.statusCode) || !CampusWebPage.sports.allows(http.url) {
            throw ProviderError.authExpired("需要登录体育场馆")
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("text/html") {
            throw ProviderError.authExpired("需要登录体育场馆")
        }

        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.serverError(code: String(http.statusCode), message: "体育场馆接口异常（HTTP \(http.statusCode)）")
        }

        return data
    }

    public static func parseRefundBalance(from root: [String: Any]) -> String? {
        let rows = extractRows(from: root, actionKey: "getSelfMoney")
        guard let first = rows.first else { return nil }
        for key in ["ZJE", "YE", "SYJE", "ZHJE", "MONEY"] {
            if let val = stringValue(first[key]), !val.isEmpty {
                if let num = Double(val) {
                    return String(format: "%.2f", num)
                }
                return val
            }
        }
        return nil
    }

    public static func extractRows(from root: [String: Any], actionKey: String) -> [[String: Any]] {
        if let datas = root["datas"] as? [String: Any],
           let actionObj = datas[actionKey] as? [String: Any],
           let rows = actionObj["rows"] as? [[String: Any]] {
            return rows
        }
        if let rows = root["rows"] as? [[String: Any]] {
            return rows
        }
        return []
    }

    private static func sportName(from dict: [String: Any]) -> String? {
        for key in ["XMMC", "XMDM_DISPLAY", "NAME", "MC"] {
            if let value = stringValue(dict[key]), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func extractPriceText(from dict: [String: Any]) -> String? {
        for key in ["DJ", "JG", "SFBZ", "JE", "FY", "PRICE", "TRANAMT", "BCJG", "SCJG"] {
            if let val = stringValue(dict[key]), !val.isEmpty, val != "null" {
                if let num = Double(val) {
                    if num == 0 { return "免费" }
                    return num.truncatingRemainder(dividingBy: 1) == 0 ? "¥\(Int(num))" : String(format: "¥%.2f", num)
                }
                return val.hasPrefix("¥") ? val : "¥\(val)"
            }
        }
        return nil
    }

    private static func stringValue(_ raw: Any?) -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let s = raw as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = raw as? NSNumber { return n.stringValue }
        return nil
    }

    private static func boolValue(_ raw: Any?) -> Bool {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = raw as? String { return s.lowercased() == "true" || s == "1" }
        return false
    }
}
