import Foundation

/// Decodable DTOs verified against SZU Library IC (`/ic-web/...`) responses & frontend JS.
public struct ICApiEnvelope<Payload: Decodable & Sendable>: Decodable, Sendable {
    public let code: Int
    public let message: String?
    public let data: Payload?
    public let count: Int?
}

public struct ICRoomMenuCampusDTO: Decodable, Sendable {
    public let id: Int
    public let name: String
    public let children: [ICRoomMenuCategoryDTO]?
}

public struct ICRoomMenuCategoryDTO: Decodable, Sendable {
    public let id: Int
    public let name: String
    public let spanDay: Bool?
}

public struct ICUserInfoDTO: Decodable, Sendable {
    public let accNo: Int?
    public let trueName: String?
    public let logonName: String?
    public let token: String?
}

public struct ICOpenTimeDTO: Decodable, Sendable {
    public let openStartTime: String?
    public let openEndTime: String?
}

public struct ICReserveSpanDTO: Decodable, Sendable {
    public let startTime: FlexibleICTimestamp?
    public let endTime: FlexibleICTimestamp?
    public let resvStatus: Int?
    public let title: String?
    public let trueName: String?

    /// Verified from `chunk-470ff438`: `isEnd = (128 & n.resvStatus) > 0`.
    public var isEndedOrInactive: Bool {
        ((resvStatus ?? 0) & 128) > 0
    }
}

public struct ICResvRuleDTO: Decodable, Equatable, Sendable {
    public let earliestResvTime: Int?
    public let latestResvTime: Int?
    public let minResvTime: Int?
    public let maxResvTime: Int?
    public let timeInterval: Int?
    public let freezingTime: Int?

    public init(
        earliestResvTime: Int? = nil,
        latestResvTime: Int? = nil,
        minResvTime: Int? = nil,
        maxResvTime: Int? = nil,
        timeInterval: Int? = nil,
        freezingTime: Int? = nil
    ) {
        self.earliestResvTime = earliestResvTime
        self.latestResvTime = latestResvTime
        self.minResvTime = minResvTime
        self.maxResvTime = maxResvTime
        self.timeInterval = timeInterval
        self.freezingTime = freezingTime
    }
}

public struct ICReserveDeviceDTO: Decodable, Sendable {
    public let devId: Int
    public let devName: String
    public let kindName: String?
    public let minUser: Int?
    public let maxUser: Int?
    public let labId: Int?
    public let labName: String?
    public let roomId: Int?
    public let roomName: String?
    public let openStart: String?
    public let openEnd: String?
    public let openTimes: [ICOpenTimeDTO]?
    public let resvInfo: [ICReserveSpanDTO]?
    public let resvRule: ICResvRuleDTO?
    public let onlyView: Bool?
}

public struct ICMyReservationDevDTO: Decodable, Sendable {
    public let devId: Int?
    private enum CodingKeys: String, CodingKey { case devId, devName, labName, roomName }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        devId = (try? values.decode(Int.self, forKey: .devId)) ??
            (try? values.decode(String.self, forKey: .devId)).flatMap(Int.init)
        devName = try values.decodeIfPresent(String.self, forKey: .devName)
        labName = try values.decodeIfPresent(String.self, forKey: .labName)
        roomName = try values.decodeIfPresent(String.self, forKey: .roomName)
    }

    public let devName: String?
    public let labName: String?
    public let roomName: String?
}

/// School responses can encode the booking account as a number or a string.
struct ICReservationAccount: Decodable, Sendable {
    let number: Int?
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer()
        number = (try? raw.decode(Int.self)) ??
            (try? raw.decode(String.self)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

public struct ICMyReservationDTO: Decodable, Sendable {
    let appAccNo: ICReservationAccount?
    public let uuid: String?
    public let resvId: Int?
    public let resvBeginTime: FlexibleICTimestamp?
    public let resvEndTime: FlexibleICTimestamp?
    public let resvStatus: Int?
    public let resvDevInfoList: [ICMyReservationDevDTO]?
    public let memo: String?
}

/// Decodes IC timestamps whether encoded as Unix milliseconds (`Int64`), Unix seconds,
/// or formatted date-time strings (`yyyy-MM-dd HH:mm[:ss]`, `yyyy/MM/dd HH:mm[:ss]`).
public struct FlexibleICTimestamp: Decodable, Equatable, Sendable {
    public let date: Date

    public init(date: Date) {
        self.date = date
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if let intValue = try? container.decode(Int64.self) {
            if intValue > 10_000_000_000 {
                self.date = Date(timeIntervalSince1970: Double(intValue) / 1000.0)
            } else {
                self.date = Date(timeIntervalSince1970: Double(intValue))
            }
            return
        }

        if let doubleValue = try? container.decode(Double.self) {
            if doubleValue > 10_000_000_000 {
                self.date = Date(timeIntervalSince1970: doubleValue / 1000.0)
            } else {
                self.date = Date(timeIntervalSince1970: doubleValue)
            }
            return
        }

        if let stringValue = try? container.decode(String.self) {
            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let numeric = Double(trimmed) {
                self.date = numeric > 10_000_000_000
                    ? Date(timeIntervalSince1970: numeric / 1000.0)
                    : Date(timeIntervalSince1970: numeric)
                return
            }
            if let parsed = Self.parseDateString(trimmed) {
                self.date = parsed
                return
            }
        }

        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported IC timestamp format")
    }

    public static func parseDateString(_ raw: String) -> Date? {
        let formats = [
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
            "yyyy/MM/dd HH:mm:ss",
            "yyyy/MM/dd HH:mm",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
        ]
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current

        for fmt in formats {
            formatter.dateFormat = fmt
            if let d = formatter.date(from: raw) {
                return d
            }
        }
        return nil
    }
}

public enum LibraryCategoryMetadata {
    public static func inferSpaceType(from name: String) -> LibrarySpaceType {
        if name.contains("静音舱") {
            return .silentPod
        }
        if name.contains("研讨") || name.contains("研修") {
            return .discussionRoom
        }
        return .studySpace
    }

    public static func inferFloor(from name: String) -> String {
        let floorMap: [(String, String)] = [
            ("一楼", "1F"), ("二楼", "2F"), ("三楼", "3F"), ("四楼", "4F"),
            ("五楼", "5F"), ("六楼", "6F"), ("七楼", "7F"), ("八楼", "8F"),
        ]
        for (zh, short) in floorMap where name.contains(zh) {
            if name.contains("D3") { return "\(short)·D3" }
            if name.contains("D2") { return "\(short)·D2" }
            if name.contains("南馆") { return "南馆 \(short)" }
            if name.contains("北馆") { return "北馆 \(short)" }
            return short
        }
        if name.contains("南馆") { return "南馆" }
        if name.contains("中央图书馆") || name.contains("丽湖") { return "中央馆" }
        return "图书馆"
    }
}
