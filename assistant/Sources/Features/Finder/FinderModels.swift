import Foundation

enum FinderPurpose: String, Codable, CaseIterable, Sendable {
    case any = "全部用途", recite = "背书", meeting = "开线上会议", music = "练琴", discuss = "同学讨论"
    case quiet = "安静独处", interview = "网络面试"

    var library: Bool { self != .music && self != .interview && self != .meeting }
    var community: Bool { self != .recite && self != .quiet }

    func accepts(_ type: LibrarySpaceType) -> Bool {
        switch self {
        case .any: true
        case .recite, .quiet: type == .silentPod
        case .discuss: type == .discussionRoom
        default: false
        }
    }

    func accepts(_ venue: CommunityVenue) -> Bool {
        switch self {
        case .any: true
        case .meeting, .discuss: venue.typeName == CommunitySpaceKind.meeting.rawValue
        case .music: venue.typeName == CommunitySpaceKind.music.rawValue
        case .interview: venue.isInterview
        default: false
        }
    }
}

struct FinderQuery: Codable, Hashable, Sendable {
    var day: Date
    var from: Int = 8 * 60
    var until: Int = 22 * 60
    var minutes: Int = 60
    var campus: Campus = .yuehai
    var purpose: FinderPurpose = .any
    var party: LibraryCapacityGroup?
    var room = ""

    var date: String { CommunityScheduleClock.iso(day) }
    var summary: String {
        [campus.displayName, purpose.rawValue, party?.rawValue, room.isEmpty ? nil : room,
         "\(FinderInterval.time(from))–\(FinderInterval.time(until))", "至少 \(minutes) 分钟"].compactMap { $0 }.joined(separator: " · ")
    }
    func at(_ minutes: Int) -> Date { day.addingTimeInterval(Double(minutes) * 60) }
    func expired(at now: Date) -> Bool { at(until - minutes) <= now }
    var valid: Bool { 0 <= from && until <= 1440 && minutes >= 15 && from + minutes <= until }
    func matches(_ cabin: LibraryCabin) -> Bool {
        guard cabin.campus == campus, purpose.accepts(cabin.spaceType), party == nil || party == cabin.capacityGroup,
              max(minutes, cabin.minResvMinutes) <= cabin.maxResvMinutes else { return false }
        if let party, let minimum = cabin.minimumParticipants {
            let capacity: [LibraryCapacityGroup: Int] = [.single: 1, .double: 2, .quad: 4]
            if let n = capacity[party], n < minimum { return false }
        }
        if purpose == .quiet, cabin.capacityGroup != .single || (cabin.minimumParticipants ?? 1) > 1 { return false }
        return room.isEmpty || (cabin.floor + cabin.categoryName + cabin.name).localizedStandardContains(room)
    }

    func matches(_ venue: CommunityVenue) -> Bool {
        let row = CommunityDirectoryRow(venue)
        guard row.group.campus == campus.displayName, venue.isOpen, purpose.accepts(venue),
              minutes <= venue.dailySlotLimit * 30, room.isEmpty || (row.group.community + row.name).localizedStandardContains(room)
        else { return false }
        // The community directory has no numeric capacity. Never claim a specific seat count.
        switch party {
        case nil: return true
        case .single: return venue.isInterview || venue.typeName == CommunitySpaceKind.music.rawValue
        case .group: return venue.typeName == CommunitySpaceKind.meeting.rawValue
        case .double, .quad: return false
        }
    }
}

struct FinderInterval: Hashable, Sendable {
    let start: Int
    let end: Int
    var label: String { "\(Self.time(start))–\(Self.time(end))" }

    static func time(_ minute: Int) -> String { String(format: "%02d:%02d", minute / 60, minute % 60) }
}

/// Each choice belongs to exactly one room and one contiguous, bookable window.
struct FinderRoom: Identifiable, Sendable {
    enum Source: Sendable {
        case library(LibraryCabin)
        case community(CommunityVenue, CommunityVenueDay)
    }
    let source: Source
    let choices: [FinderInterval]
    var id: String {
        switch source {
        case .library(let cabin): "library-\(cabin.id)"
        case .community(let venue, _): "community-\(venue.id)"
        }
    }
    var name: String {
        switch source {
        case .library(let cabin): cabin.name
        case .community(let venue, _): venue.name
        }
    }
    var location: String {
        switch source {
        case .library(let cabin):
            let extra = (cabin.minimumParticipants ?? 1) > 1 ? " · 官网添加同行人" : ""
            return "图书馆 · \(cabin.floor) · \(cabin.capacityGroup.rawValue)" + extra
        case .community(let venue, _):
            return CommunityDirectoryRow(venue).group.community +
                (venue.isInterview ? " · 须提前 2 小时并上传面试凭证" : " · 人数以使用须知为准")
        }
    }

    /// Snap to a real interval in this room only. Crossing a gap never stitches the two halves.
    func snap(from: Int, to: Int) -> FinderInterval? {
        let a = min(from, to), b = max(from, to)
        let candidates = choices.filter { $0.start <= b && $0.end >= a }
        if b - a < 5 {
            // A single click means “start here”, including at a boundary shared by two choices.
            return candidates.min { abs($0.start - a) < abs($1.start - a) }
        }
        return candidates.min {
            abs($0.start - a) + abs($0.end - b) < abs($1.start - a) + abs($1.end - b)
        }
    }

    static func slots(in day: CommunityVenueDay, for interval: FinderInterval, query: FinderQuery) -> [CommunityVenueSlot] {
        let slots = day.slots.filter { $0.startsAt >= query.at(interval.start) && $0.startsAt < query.at(interval.end) }
            .sorted { $0.startsAt < $1.startsAt }
        guard day.date == query.date, slots.count * 30 == interval.end - interval.start,
              slots.enumerated().allSatisfy({ $0.element.startsAt == query.at(interval.start + $0.offset * 30) }) else { return [] }
        return slots
    }
}

struct FinderInventory: Sendable {
    var library: LibraryScheduleSnapshot?
    var community: [(CommunityVenue, CommunityVenueDay)] = []
    var issues: [String] = []

    func results(for query: FinderQuery, now: Date, libraryMinimum: Int = 0, extraStarts: Set<Int> = [], conflicts: (Date, Date) -> Bool) -> [FinderRoom] {
        guard query.valid, !query.expired(at: now) else { return [] }
        var rooms = [FinderRoom]()
        var busy = [FinderInterval: Bool]()
        func usable(_ interval: FinderInterval) -> Bool {
            guard interval.start >= query.from, interval.end <= query.until, query.at(interval.start) > now else { return false }
            if let conflict = busy[interval] { return !conflict }
            let clash = conflicts(query.at(interval.start), query.at(interval.end))
            busy[interval] = clash
            return !clash
        }
        func include(_ source: FinderRoom.Source, _ intervals: Set<FinderInterval>) {
            let choices = intervals.filter(usable).sorted { ($0.start, $0.end) < ($1.start, $1.end) }
            if !choices.isEmpty { rooms.append(.init(source: source, choices: choices)) }
        }
        if let library, library.campus == query.campus, query.date == CommunityScheduleClock.iso(library.date) {
            for cabin in library.cabins where query.matches(cabin) {
                var intervals = Set<FinderInterval>()
                let minimum = max(query.minutes, cabin.minResvMinutes, libraryMinimum)
                guard minimum <= cabin.maxResvMinutes else { continue }
                for slot in cabin.slots where slot.status == .available {
                    guard let start = LibrarySlotBuilder.parseHHMM(slot.startTime),
                          let end = LibrarySlotBuilder.parseHHMM(slot.endTime) else { continue }
                    let lower = max(start, query.from)
                    let upper = min(end, query.until)
                    // Respect each IC opening boundary. A single submission may not span two IC slots.
                    guard lower + minimum <= upper else { continue }
                    let starts = Set(stride(from: lower, through: upper - minimum, by: 15))
                        .union([upper - minimum])
                        .union(extraStarts.filter { (lower...(upper - minimum)).contains($0) })
                    for a in starts {
                        let last = min(upper, a + cabin.maxResvMinutes)
                        for b in stride(from: a + minimum, through: last, by: 30) {
                            intervals.insert(.init(start: a, end: b))
                        }
                        intervals.insert(.init(start: a, end: last))
                    }
                }
                include(.library(cabin), intervals)
            }
        }

        for (venue, day) in community where query.matches(venue) && day.date == query.date {
            let slots = day.slots.sorted { $0.startsAt < $1.startsAt }
            var intervals = Set<FinderInterval>()
            for i in slots.indices {
                let a = Int(slots[i].startsAt.timeIntervalSince(query.day) / 60)
                for j in i..<min(i + venue.dailySlotLimit, slots.count) {
                    let slot = slots[j]
                    guard slot.index == slots[i].index + j - i,
                          slot.startsAt == query.at(a + 30 * (j - i)), slot.canBook(for: venue, at: now) else { break }
                    let duration = 30 * (j - i + 1)
                    if duration >= query.minutes { intervals.insert(.init(start: a, end: a + duration)) }
                }
            }
            include(.community(venue, day), intervals)
        }
        return rooms.sorted {
            let first = $0.choices[0], second = $1.choices[0]
            if first.start != second.start { return first.start < second.start }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

extension FinderQuery {
    /// Only fill recognized filters. Free text never leaves the device and never submits a booking.
    func parsing(_ input: String, now: Date = .now) -> FinderQuery? {
        let text = input.folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
        var output = self
        var recognized = false
        let cal = CommunityScheduleClock.calendar
        for (word, delta) in [("今天", 0), ("今晚", 0), ("明天", 1), ("明晚", 1), ("后天", 2)] where text.contains(word) {
            output.day = cal.date(byAdding: .day, value: delta, to: cal.startOfDay(for: now))!
            recognized = true
        }
        if text.contains("丽湖") { output.campus = .lihu; recognized = true }
        if text.contains("粤海") { output.campus = .yuehai; recognized = true }
        let purposes: [(String, FinderPurpose)] = [("开会", .meeting), ("会议", .meeting), ("面试", .interview),
            ("讨论", .discuss), ("研讨", .discuss), ("背书", .recite), ("琴", .music), ("安静", .quiet), ("独处", .quiet)]
        if let found = purposes.first(where: { text.contains($0.0) }) {
            output.purpose = found.1
            output.room = ""
            recognized = true
        }
        for keyword in ["静音舱", "研讨间", "会议室", "有钢琴", "无钢琴", "面试间", "心晴小屋"] where text.contains(keyword) {
            output.room = keyword
            if keyword == "静音舱" || keyword == "心晴小屋" { output.purpose = .any }
            recognized = true
        }
        let parties: [(String, LibraryCapacityGroup)] = [("单人", .single), ("1人", .single), ("双人", .double),
            ("2人", .double), ("4人", .quad), ("四人", .quad), ("多人", .group)]
        if let found = parties.first(where: { text.contains($0.0) }) {
            output.party = found.1
            recognized = true
        }
        let durations = [("一个半小时", 90), ("一小时半", 90), ("一个小时", 60), ("一小时", 60), ("半小时", 30),
                         ("两小时", 120), ("两个小时", 120), ("三小时", 180), ("三个小时", 180)]
        if let amount = text.firstMatch(of: /([0-9]+)\s*(?:个)?(分钟|小时)/) {
            guard let count = Int(amount.1), count <= 180 else { return nil }
            let minutes = count * (amount.2 == "小时" ? 60 : 1)
            guard (15...180).contains(minutes) else { return nil }
            output.minutes = minutes
            recognized = true
        } else if let found = durations.first(where: { text.contains($0.0) }) {
            output.minutes = found.1
            recognized = true
        }
        let late = text.contains("下午") || text.contains("晚")
        if let times = text.firstMatch(of: /([0-9]{1,2})(?:[:点]([0-9]{1,2})?)?\s*[-–到至]\s*([0-9]{1,2})(?:[:点]([0-9]{1,2})?)?/) {
            func minute(_ h: Substring, _ m: Substring?) -> Int? {
                guard let hours = Int(h) else { return nil }
                let minutes = m.flatMap { Int($0) } ?? 0
                guard hours <= 24, minutes < 60 else { return nil }
                return (hours + (late && hours < 12 ? 12 : 0)) * 60 + minutes
            }
            guard let a = minute(times.1, times.2), let b = minute(times.3, times.4), a < b, b <= 1440 else { return nil }
            output.from = a
            output.until = b
            recognized = true
        } else if late || text.contains("上午") {
            if text.contains("晚") { output.from = 18 * 60; output.until = 22 * 60 }
            else if late { output.from = 12 * 60; output.until = 18 * 60 }
            else { output.from = 8 * 60; output.until = 12 * 60 }
            recognized = true
        }
        return recognized ? output : nil
    }
}
