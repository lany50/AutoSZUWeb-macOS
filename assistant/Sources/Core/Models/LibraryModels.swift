import Foundation

public enum LibrarySpaceType: String, Codable, Sendable {
    case silentPod = "静音舱"
    case discussionRoom = "研讨间"
    case studySpace = "学习空间"
}

public struct LibraryRoomCategory: Identifiable, Hashable, Codable, Sendable {
    public let id: Int
    public let name: String
    public let floor: String
    public let campus: Campus
    public let spaceType: LibrarySpaceType

    public init(id: Int, name: String, floor: String, campus: Campus, spaceType: LibrarySpaceType) {
        self.id = id
        self.name = name
        self.floor = floor
        self.campus = campus
        self.spaceType = spaceType
    }
}

public enum LibrarySlotStatus: String, Codable, Sendable {
    case available
    case reserved
    case unavailable

    public var displayName: String {
        switch self {
        case .available: return "可预约"
        case .reserved: return "已预约"
        case .unavailable: return "不可约"
        }
    }
}

public struct LibraryTimeSlot: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let startTime: String
    public let endTime: String
    public let status: LibrarySlotStatus
    public let note: String?

    public var rangeText: String { "\(startTime)-\(endTime)" }

    public init(id: String, startTime: String, endTime: String, status: LibrarySlotStatus, note: String? = nil) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.status = status
        self.note = note
    }
}

public enum LibraryCapacityGroup: String, CaseIterable, Identifiable, Codable, Sendable {
    case single = "单人"
    case double = "双人"
    case quad = "四人"
    case group = "多人"

    public var id: String { rawValue }

    public static func infer(minUser: Int?, maxUser: Int?, name: String, kindName: String?) -> LibraryCapacityGroup {
        let combined = "\(name) \(kindName ?? "")"
        if combined.contains("单人") || combined.contains("1人") { return .single }
        if combined.contains("双人") || combined.contains("2人") { return .double }
        if combined.contains("四人") || combined.contains("4人") { return .quad }

        if let maxUser, maxUser > 0 {
            if maxUser <= 1 { return .single }
            if maxUser == 2 { return .double }
            if maxUser <= 4 { return .quad }
            return .group
        }
        if let minUser, minUser >= 3 { return .group }
        return .single
    }
}

public struct LibraryCabin: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let floor: String
    public let categoryId: Int
    public let categoryName: String
    public let campus: Campus
    public let spaceType: LibrarySpaceType
    public let capacityGroup: LibraryCapacityGroup
    public let slots: [LibraryTimeSlot]
    public let minimumParticipants: Int?
    public let minResvMinutes: Int
    public let maxResvMinutes: Int

    public var availableCount: Int {
        slots.filter { $0.status == .available }.count
    }

    public init(
        id: String,
        name: String,
        floor: String,
        categoryId: Int,
        categoryName: String,
        campus: Campus,
        spaceType: LibrarySpaceType,
        capacityGroup: LibraryCapacityGroup? = nil,
        slots: [LibraryTimeSlot],
        minimumParticipants: Int? = nil,
        minResvMinutes: Int = 30,
        maxResvMinutes: Int = 180
    ) {
        self.id = id
        self.name = name
        self.floor = floor
        self.categoryId = categoryId
        self.categoryName = categoryName
        self.campus = campus
        self.spaceType = spaceType
        self.capacityGroup = capacityGroup ?? LibraryCapacityGroup.infer(minUser: nil, maxUser: nil, name: name, kindName: categoryName)
        self.slots = slots
        self.minimumParticipants = minimumParticipants
        self.minResvMinutes = minResvMinutes
        self.maxResvMinutes = maxResvMinutes
    }

    /// Builds the verified SZU Library IC deep-link URL (`/#/ic/researchSpace/:type/:kindId/:campusId`).
    public func officialReservationURL(useOffCampusProxy: Bool) -> URL {
        let base = useOffCampusProxy
            ? "http://p81-172.31.3.96.ezproxy.lib.szu.edu.cn"
            : "http://172.31.3.96:81"
        // Verified route: researchSpace/:type/:kindId/:campusId (`spaceListType = 2` for campus mode)
        let urlString = "\(base)/#/ic/researchSpace/2/\(categoryId)/\(campus.libraryCampusId)"
        return URL(string: urlString) ?? Self.officialEntryURL
    }

    public static let officialEntryURL = URL(string: "https://www.lib.szu.edu.cn/space-and-facilities/discussion-room")!
}

public struct LibraryScheduleSnapshot: Codable, Sendable {
    public let campus: Campus
    public let date: Date
    public let categories: [LibraryRoomCategory]
    public let cabins: [LibraryCabin]
    public let isMockData: Bool

    public init(
        campus: Campus,
        date: Date,
        categories: [LibraryRoomCategory],
        cabins: [LibraryCabin],
        isMockData: Bool
    ) {
        self.campus = campus
        self.date = date
        self.categories = categories
        self.cabins = cabins
        self.isMockData = isMockData
    }
}
