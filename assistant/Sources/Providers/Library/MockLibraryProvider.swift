import Foundation

/// Phase 1 prototype provider for SZU Library silent pods & discussion rooms.
/// Uses verified campus & room category IDs from Phase 0 (`/ic-web/roomMenu`),
/// while all time-slot availability data is explicitly marked as MOCK (`isMockData = true`).
public final class MockLibraryProvider: LibraryProviderProtocol, Sendable {
    public let sourceKind: DataSourceKind = .mock(label: "演示数据")

    private let simulationProvider: @Sendable () async -> PrototypeStateSimulation

    public init(simulationProvider: @escaping @Sendable () async -> PrototypeStateSimulation = { .normal }) {
        self.simulationProvider = simulationProvider
    }

    public func fetchSchedule(campus: Campus, date: Date, categoryId: Int?) async throws -> LibraryScheduleSnapshot {
        try await Task.sleep(for: .milliseconds(160))

        let mode = await simulationProvider()
        switch mode {
        case .authExpired:
            throw ProviderError.authExpired("图书馆 IC 会话已失效（模拟状态），请通过官方登录窗口重新登录。")
        case .campusNetworkRequired:
            throw ProviderError.campusNetworkRequired("无法访问校内图书馆服务器 172.31.3.96:81（模拟状态），请连接深大校园网或切换校外 EZProxy 模式。")
        case .serverError:
            throw ProviderError.serverError(code: "500", message: "图书馆接口暂时无响应（模拟状态），请稍后手动刷新，当前未将其误判为无空位。")
        case .normal, .staleData:
            break
        }

        let categories = Self.categories(for: campus)
        let cabins = Self.mockCabins(for: campus, date: date)

        return LibraryScheduleSnapshot(
            campus: campus,
            date: date,
            categories: categories,
            cabins: cabins.filter { categoryId == nil || $0.categoryId == categoryId },
            isMockData: true
        )
    }

    public func fetchMyReservations() async throws -> [MyReservationItem] {
        let mode = await simulationProvider()
        switch mode {
        case .authExpired:
            throw ProviderError.authExpired("图书馆未登录，无法读取我的静音舱预约。")
        case .campusNetworkRequired:
            throw ProviderError.campusNetworkRequired("当前不在校园网，无法直连图书馆查询我的预约。")
        case .serverError:
            throw ProviderError.serverError(code: "500", message: "读取图书馆预约记录失败。")
        case .normal, .staleData:
            break
        }

        let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        return [
            MyReservationItem(
                id: "mock-lib-resv-1",
                system: .library,
                title: "南馆三楼静音舱 S302（示例）",
                location: "粤海校区 · 三楼静音舱（南馆）",
                dateText: SZUDateFormatting.ymdString(from: nextDay),
                timeRange: "14:00-16:00",
                status: .upcoming,
                priceText: nil,
                officialURL: URL(string: "http://172.31.3.96:81/#/ic/userinfo")!,
                isMockData: true
            ),
        ]
    }

    public func submitReservation(_ request: LibraryBookingRequest) async throws -> BookingSubmitResult {
        BookingSubmitResult(message: "模拟预约成功：\(request.cabinName) \(request.startTime)-\(request.endTime)")
    }

    private static func categories(for campus: Campus) -> [LibraryRoomCategory] {
        switch campus {
        case .yuehai:
            return [
                LibraryRoomCategory(id: 100570809, name: "三楼静音舱（南馆）", floor: "3F", campus: .yuehai, spaceType: .silentPod),
                LibraryRoomCategory(id: 100570810, name: "四楼静音舱（南馆）", floor: "4F", campus: .yuehai, spaceType: .silentPod),
                LibraryRoomCategory(id: 100570811, name: "五楼静音舱（南馆）", floor: "5F", campus: .yuehai, spaceType: .silentPod),
                LibraryRoomCategory(id: 100570815, name: "四楼研讨间（南馆）", floor: "4F", campus: .yuehai, spaceType: .discussionRoom),
            ]
        case .lihu:
            return [
                LibraryRoomCategory(id: 100570808, name: "静音舱", floor: "中央馆", campus: .lihu, spaceType: .silentPod),
                LibraryRoomCategory(id: 100570804, name: "三楼研讨空间（D3）", floor: "3F", campus: .lihu, spaceType: .discussionRoom),
                LibraryRoomCategory(id: 100570805, name: "二楼研讨空间（D2）", floor: "2F", campus: .lihu, spaceType: .discussionRoom),
            ]
        }
    }

    private static func mockCabins(for campus: Campus, date: Date) -> [LibraryCabin] {
        let dayOffset = abs(Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: Date()), to: Calendar.current.startOfDay(for: date)).day ?? 0)

        switch campus {
        case .yuehai:
            return [
                LibraryCabin(
                    id: "9101",
                    name: "南馆三楼静音舱 S301",
                    floor: "3F",
                    categoryId: 100570809,
                    categoryName: "三楼静音舱（南馆）",
                    campus: .yuehai,
                    spaceType: .silentPod,
                    slots: makeSlots(prefix: "yh-3f-s301-\(dayOffset)", pattern: dayOffset == 0
                        ? [.unavailable, .reserved, .available, .available, .reserved, .available]
                        : [.available, .available, .reserved, .available, .available, .available])
                ),
                LibraryCabin(
                    id: "9102",
                    name: "南馆三楼静音舱 S302",
                    floor: "3F",
                    categoryId: 100570809,
                    categoryName: "三楼静音舱（南馆）",
                    campus: .yuehai,
                    spaceType: .silentPod,
                    slots: makeSlots(prefix: "yh-3f-s302-\(dayOffset)", pattern: dayOffset == 0
                        ? [.unavailable, .reserved, .reserved, .available, .available, .reserved]
                        : [.available, .reserved, .available, .available, .available, .available])
                ),
                LibraryCabin(
                    id: "9103",
                    name: "南馆四楼静音舱 S401",
                    floor: "4F",
                    categoryId: 100570810,
                    categoryName: "四楼静音舱（南馆）",
                    campus: .yuehai,
                    spaceType: .silentPod,
                    slots: makeSlots(prefix: "yh-4f-s401-\(dayOffset)", pattern: dayOffset == 0
                        ? [.unavailable, .available, .reserved, .reserved, .available, .available]
                        : [.available, .available, .available, .reserved, .available, .available])
                ),
                LibraryCabin(
                    id: "9104",
                    name: "南馆五楼静音舱 S501",
                    floor: "5F",
                    categoryId: 100570811,
                    categoryName: "五楼静音舱（南馆）",
                    campus: .yuehai,
                    spaceType: .silentPod,
                    slots: makeSlots(prefix: "yh-5f-s501-\(dayOffset)", pattern: [
                        .unavailable, .reserved, .reserved, .reserved, .reserved, .available,
                    ])
                ),
                LibraryCabin(
                    id: "9105",
                    name: "南馆四楼研讨间 D403（3-6人）",
                    floor: "4F",
                    categoryId: 100570815,
                    categoryName: "四楼研讨间（南馆）",
                    campus: .yuehai,
                    spaceType: .discussionRoom,
                    capacityGroup: .group,
                    slots: makeSlots(prefix: "yh-4f-d403-\(dayOffset)", pattern: [
                        .unavailable, .available, .available, .reserved, .available, .available,
                    ])
                ),
            ]
        case .lihu:
            return [
                LibraryCabin(
                    id: "9106",
                    name: "丽湖中央馆静音舱 A01",
                    floor: "中央馆",
                    categoryId: 100570808,
                    categoryName: "静音舱",
                    campus: .lihu,
                    spaceType: .silentPod,
                    slots: makeSlots(prefix: "lh-pod-01-\(dayOffset)", pattern: [
                        .unavailable, .available, .reserved, .available, .available, .available,
                    ])
                ),
                LibraryCabin(
                    id: "9107",
                    name: "丽湖中央馆静音舱 A02",
                    floor: "中央馆",
                    categoryId: 100570808,
                    categoryName: "静音舱",
                    campus: .lihu,
                    spaceType: .silentPod,
                    slots: makeSlots(prefix: "lh-pod-02-\(dayOffset)", pattern: [
                        .unavailable, .reserved, .reserved, .available, .reserved, .available,
                    ])
                ),
                LibraryCabin(
                    id: "9108",
                    name: "中央馆 D3 研讨间 301",
                    floor: "3F",
                    categoryId: 100570804,
                    categoryName: "三楼研讨空间（D3）",
                    campus: .lihu,
                    spaceType: .discussionRoom,
                    capacityGroup: .group,
                    slots: makeSlots(prefix: "lh-d3-301-\(dayOffset)", pattern: [
                        .unavailable, .available, .available, .available, .reserved, .available,
                    ])
                ),
            ]
        }
    }

    private static func makeSlots(prefix: String, pattern: [LibrarySlotStatus]) -> [LibraryTimeSlot] {
        let windows = [
            ("08:30", "10:00"),
            ("10:00", "12:00"),
            ("14:00", "16:00"),
            ("16:00", "18:00"),
            ("18:30", "20:00"),
            ("20:00", "21:30"),
        ]
        return zip(windows, pattern).enumerated().map { index, pair in
            let ((start, end), status) = pair
            return LibraryTimeSlot(
                id: "\(prefix)-\(index)",
                startTime: start,
                endTime: end,
                status: status,
                note: status == .unavailable ? "已过预约时段" : nil
            )
        }
    }
}
