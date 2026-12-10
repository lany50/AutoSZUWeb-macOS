import Foundation

/// Phase 1 prototype provider for SZU Sports Venue reservations (`lwSzuCgyy`).
/// All venue availability and price rows are explicitly labeled as MOCK (`isMockData = true`).
public final class MockSportsProvider: SportsProviderProtocol, Sendable {
    public let sourceKind: DataSourceKind = .mock(label: "演示数据")

    private let simulationProvider: @Sendable () async -> PrototypeStateSimulation

    public init(simulationProvider: @escaping @Sendable () async -> PrototypeStateSimulation = { .normal }) {
        self.simulationProvider = simulationProvider
    }

    public func fetchSchedule(
        campus: Campus,
        date: Date,
        sportType: String?,
        bookingMode: SportsBookingMode,
        selectedTimeRange: String?
    ) async throws -> SportsScheduleSnapshot {
        try await Task.sleep(for: .milliseconds(190))

        let simulation = await simulationProvider()
        switch simulation {
        case .authExpired:
            throw ProviderError.authExpired("统一身份认证会话已失效（模拟状态），请重新扫码或登录 ehall。")
        case .campusNetworkRequired:
            throw ProviderError.campusNetworkRequired("体育场馆接口在当前网络下不可访问（模拟状态），请确认校园网连接状态。")
        case .serverError:
            throw ProviderError.serverError(code: "503", message: "体育场馆服务响应超时（模拟状态），数据未能读取，未误判为已约满。")
        case .normal, .staleData:
            break
        }

        let dateText = SZUDateFormatting.ymdString(from: date)
        let all = Self.mockSlots(for: campus, dateText: dateText)
        let sportTypes = Array(Set(all.map(\.sportType))).sorted()
        let sport = sportType.flatMap { sportTypes.contains($0) ? $0 : nil } ?? (sportTypes.contains("羽毛球") ? "羽毛球" : sportTypes.first ?? "全部")
        let bySport = all.filter { $0.sportType == sport }
        let mode = bySport.contains { $0.bookingMode == bookingMode } ? bookingMode : (bySport.first?.bookingMode ?? bookingMode)
        let matched = bySport.filter { $0.bookingMode == mode }
        let uniqueTimes = Array(Set(matched.map(\.timeRange))).sorted().map { time in
            SportsTimeSlotOption(code: time, isDisabled: !matched.contains { $0.timeRange == time && $0.status == .available })
        }
        let selected = uniqueTimes.first { $0.code == selectedTimeRange && !$0.isDisabled }?.code ?? uniqueTimes.first { !$0.isDisabled }?.code
        return SportsScheduleSnapshot(
            campus: campus, date: date,
            availableDates: (0..<4).compactMap { Calendar.current.date(byAdding: .day, value: $0, to: Calendar.current.startOfDay(for: Date())) }.map(SZUDateFormatting.ymdString),
            sportTypes: sportTypes, activeSportType: sport, effectiveMode: mode,
            timeSlots: uniqueTimes, selectedTimeRange: selected, venues: Array(Set(matched.map(\.venueName))).sorted(),
            slots: matched.filter { $0.timeRange == selected },
            refundBalanceText: "0.00",
            isMockData: true
        )
    }

    public func submitReservation(slot: SportsVenueSlot) async throws -> BookingSubmitResult {
        BookingSubmitResult(
            message: "模拟预约成功：\(slot.venueName) \(slot.courtNumber)（\(slot.timeRange)）",
            requiresPayment: false,
            followUpURL: SportsVenueSlot.myBookingURL
        )
    }

    public func fetchMyReservations() async throws -> [MyReservationItem] {
        let simulation = await simulationProvider()
        switch simulation {
        case .authExpired:
            throw ProviderError.authExpired("体育场馆未登录，无法读取我的预约记录。")
        case .campusNetworkRequired:
            throw ProviderError.campusNetworkRequired("当前网络无法读取体育场馆预约记录。")
        case .serverError:
            throw ProviderError.serverError(code: "503", message: "读取体育场馆预约记录失败。")
        case .normal, .staleData:
            break
        }

        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        return [
            MyReservationItem(
                id: "mock-sports-resv-1",
                system: .sports,
                title: "羽毛球 · 3号场地（示例）",
                location: "粤海校区 · 元平体育馆羽毛球馆",
                dateText: SZUDateFormatting.ymdString(from: tomorrow),
                timeRange: "19:00-20:00",
                status: .pendingPayment,
                priceText: "¥30（示例价）",
                paymentOrderID: "mock-sports-order-1",
                officialURL: SportsVenueSlot.myBookingURL,
                isMockData: true
            ),
        ]
    }

    private static func mockSlots(for campus: Campus, dateText: String) -> [SportsVenueSlot] {
        switch campus {
        case .yuehai:
            return [
                SportsVenueSlot(
                    id: "yh-badminton-1-18",
                    campus: .yuehai,
                    sportType: "羽毛球",
                    venueName: "元平体育馆羽毛球馆",
                    courtNumber: "1号场",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "18:00-19:00",
                    status: .reserved,
                    priceText: "¥30/时", courtWID: "mock-yh-badminton-1-18"
                ),
                SportsVenueSlot(
                    id: "yh-badminton-3-19",
                    campus: .yuehai,
                    sportType: "羽毛球",
                    venueName: "元平体育馆羽毛球馆",
                    courtNumber: "3号场",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "19:00-20:00",
                    status: .available,
                    priceText: "¥30/时", courtWID: "mock-yh-badminton-3-19"
                ),
                SportsVenueSlot(
                    id: "yh-badminton-6-19",
                    campus: .yuehai, sportType: "羽毛球", venueName: "元平体育馆羽毛球馆",
                    courtNumber: "6号场", bookingMode: .package, dateText: dateText, timeRange: "19:00-20:00",
                    status: .available, priceText: "¥30/时", courtWID: "mock-yh-badminton-6-19"
                ),
                SportsVenueSlot(
                    id: "yh-badminton-2-19",
                    campus: .yuehai, sportType: "羽毛球", venueName: "南区体育馆羽毛球场",
                    courtNumber: "2号场", bookingMode: .package, dateText: dateText, timeRange: "19:00-20:00",
                    status: .available, priceText: "¥30/时", courtWID: "mock-yh-badminton-2-19"
                ),
                SportsVenueSlot(
                    id: "yh-badminton-5-20",
                    campus: .yuehai,
                    sportType: "羽毛球",
                    venueName: "南区体育馆羽毛球场",
                    courtNumber: "5号场",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "20:00-21:00",
                    status: .available,
                    priceText: "¥30/时", courtWID: "mock-yh-badminton-5-20"
                ),
                SportsVenueSlot(
                    id: "yh-pingpong-2-16",
                    campus: .yuehai,
                    sportType: "乒乓球",
                    venueName: "元平体育馆乒乓球室",
                    courtNumber: "2号台",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "16:00-17:00",
                    status: .available,
                    priceText: "¥10/时", courtWID: "mock-yh-pingpong-2-16"
                ),
                SportsVenueSlot(
                    id: "yh-tennis-1-19",
                    campus: .yuehai,
                    sportType: "网球",
                    venueName: "南区室外网球场",
                    courtNumber: "A2场",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "19:00-20:00",
                    status: .available,
                    priceText: "¥40/时", courtWID: "mock-yh-tennis-1-19"
                ),
                SportsVenueSlot(
                    id: "yh-swim-1-17",
                    campus: .yuehai,
                    sportType: "游泳",
                    venueName: "南区游泳馆",
                    courtNumber: "散场入场",
                    bookingMode: .dismissal,
                    dateText: dateText,
                    timeRange: "17:00-19:00",
                    status: .available,
                    priceText: "¥15/次", courtWID: "mock-yh-swim-1-17"
                ),
                SportsVenueSlot(
                    id: "yh-basketball-1-21",
                    campus: .yuehai,
                    sportType: "篮球",
                    venueName: "元平体育馆篮球副馆",
                    courtNumber: "半场B",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "21:00-22:00",
                    status: .unavailable,
                    priceText: "¥80/时"
                ),
            ]
        case .lihu:
            return [
                SportsVenueSlot(
                    id: "lh-badminton-2-18",
                    campus: .lihu,
                    sportType: "羽毛球",
                    venueName: "丽湖至畅体育馆",
                    courtNumber: "2号场",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "18:00-19:00",
                    status: .available,
                    priceText: "¥30/时", courtWID: "mock-lh-badminton-2-18"
                ),
                SportsVenueSlot(
                    id: "lh-badminton-4-19",
                    campus: .lihu,
                    sportType: "羽毛球",
                    venueName: "丽湖至畅体育馆",
                    courtNumber: "4号场",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "19:00-20:00",
                    status: .reserved,
                    priceText: "¥30/时", courtWID: "mock-lh-badminton-4-19"
                ),
                SportsVenueSlot(
                    id: "lh-pingpong-1-19",
                    campus: .lihu,
                    sportType: "乒乓球",
                    venueName: "丽湖至畅体育馆乒乓球区",
                    courtNumber: "1号台",
                    bookingMode: .package,
                    dateText: dateText,
                    timeRange: "19:00-20:00",
                    status: .available,
                    priceText: "¥10/时", courtWID: "mock-lh-pingpong-1-19"
                ),
                SportsVenueSlot(
                    id: "lh-gym-1-20",
                    campus: .lihu,
                    sportType: "健身",
                    venueName: "丽湖健身房",
                    courtNumber: "散场",
                    bookingMode: .dismissal,
                    dateText: dateText,
                    timeRange: "20:00-21:30",
                    status: .available,
                    priceText: "¥10/次", courtWID: "mock-lh-gym-1-20"
                ),
            ]
        }
    }
}
