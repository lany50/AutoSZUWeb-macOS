import Foundation

struct LibraryQuery: Hashable {
    let campus: Campus
    let date: Date
    let category: Int?

    var cacheKey: String {
        "lib-all-v2_\(campus.rawValue)_\(SZUDateFormatting.compactYMDString(from: date))_\(category.map(String.init) ?? "all")"
    }
}

struct SportsQuery: Hashable {
    let campus: Campus
    let date: Date
    let sport: String
    let mode: SportsBookingMode
    let time: String?

    var cacheKey: String {
        "sport-v2_\(campus.rawValue)_\(SZUDateFormatting.compactYMDString(from: date))_\(sport)_\(mode.rawValue)_\(time ?? "first")"
    }
}

enum LibraryDayPeriod: String, CaseIterable, Identifiable {
    case all = "全天", morning = "上午", afternoon = "下午", evening = "晚上"
    var id: Self { self }

    func visiblePortion(of slot: LibraryTimeSlot, minDuration: Int) -> LibraryTimeSlot? {
        guard let start = LibrarySlotBuilder.parseHHMM(slot.startTime),
              let end = LibrarySlotBuilder.parseHHMM(slot.endTime) else { return nil }
        let bounds: (Int, Int)
        switch self {
        case .all: bounds = (0, 1440)
        case .morning: bounds = (0, 720)
        case .afternoon: bounds = (720, 1080)
        case .evening: bounds = (1080, 1440)
        }
        let a = max(start, bounds.0), b = min(end, bounds.1)
        guard b > a else { return nil }
        let tooShort = slot.status == .available && b - a < max(15, minDuration)
        return LibraryTimeSlot(id: slot.id,
            startTime: a == start ? slot.startTime : LibrarySlotBuilder.formatHHMM(a),
            endTime: b == end ? slot.endTime : LibrarySlotBuilder.formatHHMM(b),
            status: tooShort ? .unavailable : slot.status,
            note: tooShort ? "不足最短预约时长" : slot.note)
    }
}

struct LibraryBookingSelection: Identifiable, Hashable {
    let cabin: LibraryCabin
    let slot: LibraryTimeSlot
    let date: Date
    var id: String { "\(date.timeIntervalSince1970)_\(cabin.id)_\(slot.id)_\(slot.rangeText)" }

    static func results(in snapshot: LibraryScheduleSnapshot, category: Int?, capacity: LibraryCapacityGroup?,
                        period: LibraryDayPeriod, onlyAvailable: Bool) -> [Self] {
        snapshot.cabins.flatMap { cabin -> [Self] in
            guard category == nil || cabin.categoryId == category,
                  capacity == nil || cabin.capacityGroup == capacity else { return [] }
            return cabin.slots.compactMap { original in
                guard let slot = period.visiblePortion(of: original, minDuration: cabin.minResvMinutes),
                      !onlyAvailable || slot.status == .available else { return nil }
                return Self(cabin: cabin, slot: slot, date: snapshot.date)
            }
        }
    }
}

/// Per-session controls survive SwiftUI replacing one workspace tab with another.
struct LibraryBrowsingState {
    var capacity: LibraryCapacityGroup?
    var period: LibraryDayPeriod = .all
    var onlyAvailable = true
    var selectedID: String?
    var expanded = false
    var draft: LibraryTimeDraft?
}

struct LibraryTimeDraft {
    let selectionID: String
    let start: String
    let end: String
}

struct SportsBrowsingState {
    var onlyAvailable = true
    var selectedID: String?
    var showBalances = false
}
