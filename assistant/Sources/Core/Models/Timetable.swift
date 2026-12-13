import Foundation
import Observation

struct AgendaEntry: Codable, Equatable, Hashable, Sendable {
    let title: String
    let location: String
    let start: Date
    let end: Date

    func overlaps(_ a: Date, _ b: Date, buffer: Int = 0) -> Bool {
        let margin = Double(buffer) * 60
        return a < b && start.addingTimeInterval(-margin) < b && end.addingTimeInterval(margin) > a
    }

    var times: String { "\(CommunityScheduleClock.time(start))–\(CommunityScheduleClock.time(end))" }

    static func reservation(_ item: MyReservationItem) -> AgendaEntry? {
        guard [.active, .upcoming, .pendingPayment].contains(item.status),
              let start = item.startDate, let end = item.endDate, end > start else { return nil }
        return .init(title: item.title + (item.status == .pendingPayment ? "（待支付）" : ""),
                     location: item.location, start: start, end: end)
    }
}

enum TimetableError: LocalizedError {
    case malformed, unsupported, tooLarge, noEntries, badClassrooms
    var errorDescription: String? {
        switch self {
        case .malformed: "无法识别这份课表。请检查事件的起止时间和时区。"
        case .unsupported: "课表含不支持的重复规则或例外。请先导出为单次、每日或每周的日程。"
        case .tooLarge: "文件过大或日程过多，请仅导出本学期的日程。"
        case .noEntries: "文件中没有有效日程。"
        case .badClassrooms: "请用 UTF-8 CSV，每行依次填写日期、开始、结束、校区、教室，例如 2026-12-14,14:00,16:00,粤海,教学楼101。"
        }
    }
}

/// Parse common semester calendars locally. Never silently drop an unsupported recurrence.
enum TimetableReader {
    private struct Line {
        let name: String
        let value: String
        let zone: String?
        init?(_ text: String) {
            guard let colon = text.firstIndex(of: ":") else { return nil }
            let parts = text[..<colon].split(separator: ";")
            guard let key = parts.first else { return nil }
            name = key.uppercased()
            value = String(text[text.index(after: colon)...])
            zone = parts.dropFirst().first { $0.uppercased().hasPrefix("TZID=") }
                .map { String($0.dropFirst(5)).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }

        var decoded: String {
            String(value.replacingOccurrences(of: "\\n", with: " ").replacingOccurrences(of: "\\N", with: " ")
                .replacingOccurrences(of: "\\,", with: ",").replacingOccurrences(of: "\\;", with: ";")
                .replacingOccurrences(of: "\\\\", with: "\\").prefix(256))
        }
    }

    private static func timezone(_ id: String?) throws -> TimeZone {
        guard let id else { return CommunityScheduleClock.calendar.timeZone }
        if id == "China Standard Time" { return CommunityScheduleClock.calendar.timeZone }
        guard let tz = TimeZone(identifier: id) else { throw TimetableError.malformed }
        return tz
    }

    private static func parse(_ text: String, zone: TimeZone) throws -> Date {
        let utc = text.hasSuffix("Z")
        let raw = utc ? String(text.dropLast()) : text
        let bytes = Array(raw.utf8)
        guard [8, 13, 15].contains(bytes.count), bytes.count == 8 || bytes[8] == 84 else { throw TimetableError.malformed }
        func n(_ index: Int, _ length: Int = 2) throws -> Int {
            guard index + length <= bytes.count else { return 0 }
            var v = 0
            for x in bytes[index..<(index + length)] {
                guard (48...57).contains(x) else { throw TimetableError.malformed }
                v = v * 10 + Int(x - 48)
            }
            return v
        }
        var calendar = CommunityScheduleClock.calendar
        calendar.timeZone = utc ? TimeZone(secondsFromGMT: 0)! : zone
        let parts = try DateComponents(year: n(0, 4), month: n(4), day: n(6), hour: n(9), minute: n(11), second: n(13))
        guard parts.isValidDate(in: calendar), let date = calendar.date(from: parts) else { throw TimetableError.malformed }
        return date
    }

    static func read(_ url: URL, classrooms: Bool = false) throws -> [AgendaEntry] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 2_000_001) ?? Data()
        guard data.count <= 2_000_000 else { throw TimetableError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw TimetableError.malformed }
        let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
        return try classrooms ? rooms(cleaned) : events(cleaned)
    }

    static func rooms(_ text: String) throws -> [AgendaEntry] {
        var result = Set<AgendaEntry>()
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"")))
            }
            if fields.first == "日期" { continue }
            guard fields.count == 5, !fields[3].isEmpty, !fields[4].isEmpty,
                  let start = NotificationManager.parseStartDate(dateText: fields[0], timeRange: fields[1]),
                  let end = NotificationManager.parseStartDate(dateText: fields[0], timeRange: fields[2]),
                  CommunityScheduleClock.iso(start) == fields[0], CommunityScheduleClock.time(start) == fields[1],
                  CommunityScheduleClock.time(end) == fields[2], end > start else { throw TimetableError.badClassrooms }
            result.insert(AgendaEntry(title: fields[4], location: fields[3], start: start, end: end))
            if result.count > 5000 { throw TimetableError.tooLarge }
        }
        guard !result.isEmpty else { throw TimetableError.noEntries }
        return result.sorted { $0.start < $1.start }
    }

    static func events(_ string: String) throws -> [AgendaEntry] {
        let unfolded = string.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n ", with: "").replacingOccurrences(of: "\n\t", with: "")
        var entries = Set<AgendaEntry>()
        var inside = false, alarm = false
        var lines = [Line]()
        var work = 0
        for raw in unfolded.split(separator: "\n") {
            let text = String(raw)
            switch text.uppercased() {
            case "BEGIN:VEVENT":
                guard !inside else { throw TimetableError.malformed }
                inside = true
                lines = []
            case "END:VEVENT":
                guard inside, !alarm else { throw TimetableError.malformed }
                inside = false
                try expand(lines, entries: &entries, work: &work)
                if entries.count > 5000 { throw TimetableError.tooLarge }
            case "BEGIN:VALARM": alarm = true
            case "END:VALARM": alarm = false
            default:
                if inside, !alarm, let line = Line(text) { lines.append(line) }
            }
        }
        guard !inside else { throw TimetableError.malformed }
        guard !entries.isEmpty else { throw TimetableError.noEntries }
        return entries.sorted { $0.start < $1.start }
    }

    private static func expand(_ lines: [Line], entries: inout Set<AgendaEntry>, work: inout Int) throws {
        func field(_ name: String) -> Line? { lines.first { $0.name == name } }
        guard field("RECURRENCE-ID") == nil, field("RDATE") == nil, field("EXRULE") == nil,
              lines.filter({ $0.name == "RRULE" }).count <= 1 else { throw TimetableError.unsupported }
        if field("STATUS")?.value == "CANCELLED" || field("TRANSP")?.value == "TRANSPARENT" { return }
        guard let first = field("DTSTART") else { throw TimetableError.malformed }
        var c = CommunityScheduleClock.calendar
        c.timeZone = first.value.hasSuffix("Z") ? TimeZone(secondsFromGMT: 0)! : try timezone(first.zone)
        c.firstWeekday = 2
        let start = try parse(first.value, zone: c.timeZone)
        let end: Date
        if let last = field("DTEND") {
            end = try parse(last.value, zone: last.zone == nil ? c.timeZone : timezone(last.zone))
        } else if first.value.count == 8, field("DURATION") == nil {
            end = c.date(byAdding: .day, value: 1, to: start)!
        } else if let duration = field("DURATION")?.value, duration.hasPrefix("PT") {
            var seconds = 0, value = 0
            for ch in duration.dropFirst(2) {
                if let digit = ch.wholeNumberValue, value < 100000 { value = value * 10 + digit }
                else if let unit = ["H":3600, "M":60, "S":1][String(ch)] { seconds += value * unit; value = 0 }
                else { throw TimetableError.unsupported }
            }
            guard value == 0 else { throw TimetableError.unsupported }
            end = start.addingTimeInterval(TimeInterval(seconds))
        } else { throw TimetableError.malformed }
        guard end > start else { throw TimetableError.malformed }
        let title = field("SUMMARY")?.decoded ?? "日程"
        let location = field("LOCATION")?.decoded ?? ""
        var exceptions = Set<Date>()
        for row in lines where row.name == "EXDATE" {
            for text in row.value.split(separator: ",") {
                exceptions.insert(try parse(String(text), zone: row.zone == nil ? c.timeZone : timezone(row.zone)))
            }
        }
        func append(_ day: Date) {
            if !exceptions.contains(day) {
                entries.insert(.init(title: title, location: location, start: day,
                                     end: day.addingTimeInterval(end.timeIntervalSince(start))))
            }
        }
        guard let rule = field("RRULE")?.value else { append(start); return }
        var options: [String: String] = [:]
        for pair in rule.uppercased().split(separator: ";") {
            let parts = pair.split(separator: "=")
            guard parts.count == 2, ["FREQ", "UNTIL", "COUNT", "INTERVAL", "BYDAY", "WKST"].contains(parts[0]),
                  options[String(parts[0])] == nil else { throw TimetableError.unsupported }
            options[String(parts[0])] = String(parts[1])
        }
        guard let frequency = options["FREQ"], ["DAILY","WEEKLY"].contains(frequency),
              let interval = Int(options["INTERVAL"] ?? "1"), interval > 0,
              let count = Int(options["COUNT"] ?? "10000"), count > 0 else { throw TimetableError.unsupported }
        let names = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
        guard let firstWeekday = names.firstIndex(of: options["WKST"] ?? "MO") else { throw TimetableError.unsupported }
        c.firstWeekday = firstWeekday + 1
        let days = options["BYDAY"]?.components(separatedBy: ",") ?? []
        guard days.allSatisfy(names.contains) else { throw TimetableError.unsupported }
        let limit = try options["UNTIL"].map {
            try parse($0, zone: c.timeZone).addingTimeInterval($0.count == 8 ? 86399 : 0)
        }
        let week = c.dateInterval(of: .weekOfYear, for: start)!.start
        let offset = c.dateComponents([.day], from: week, to: c.startOfDay(for: start)).day ?? 0
        var n = 0
        // An open-ended course is imported for one academic year from its first class.
        for i in 0...730 {
            work += 1
            guard work <= 150000 else { throw TimetableError.tooLarge }
            let day = c.date(byAdding: .day, value: i, to: start)!
            if let limit, day > limit { return }
            if limit == nil && options["COUNT"] == nil && i >= 366 { return }
            let weekday = names[c.component(.weekday, from: day) - 1]
            if !days.isEmpty && !days.contains(weekday) { continue }
            if frequency == "WEEKLY" {
                if ((i + offset) / 7) % interval != 0 || (days.isEmpty && i % 7 != 0) { continue }
            } else if i % interval != 0 { continue }
            append(day)
            n += 1
            if n >= count { return }
        }
        throw TimetableError.tooLarge
    }
}

@MainActor @Observable
final class Timetable {
    private let defaults: UserDefaults
    private(set) var courses: [AgendaEntry]
    private(set) var classrooms: [AgendaEntry]
    private(set) var buses: [AgendaEntry]
    var companions: [[AgendaEntry]] = []
    var buffer: Int { didSet { defaults.set(buffer, forKey: "agenda.buffer") } }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        func load(_ key: String) -> [AgendaEntry] {
            guard let data = defaults.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([AgendaEntry].self, from: data)) ?? []
        }
        courses = load("agenda.courses")
        classrooms = load("agenda.rooms")
        buses = load("agenda.buses")
        buffer = min(30, max(0, defaults.integer(forKey: "agenda.buffer")))
    }

    func replace(_ entries: [AgendaEntry], rooms: Bool = false, bus: Bool = false) {
        let key = rooms ? "agenda.rooms" : bus ? "agenda.buses" : "agenda.courses"
        if rooms { classrooms = entries } else if bus { buses = entries } else { courses = entries }
        if entries.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(try? JSONEncoder().encode(entries), forKey: key) }
    }

    static func gaps(on day: Date, after now: Date, entries: [AgendaEntry], buffer: Int) -> [DateInterval] {
        let base = CommunityScheduleClock.calendar.startOfDay(for: day)
        let bounds = base.addingTimeInterval(22 * 3600)
        var cursor = max(base.addingTimeInterval(8 * 3600), Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970 / 60) * 60))
        let margin = Double(buffer * 60)
        var result: [DateInterval] = []
        for entry in entries.sorted(by: { $0.start < $1.start }) {
            let lo = entry.start.addingTimeInterval(-margin)
            let hi = entry.end.addingTimeInterval(margin)
            guard hi > cursor, cursor < bounds else { continue }
            if min(bounds, lo).timeIntervalSince(cursor) >= 1800 {
                result.append(.init(start: cursor, end: min(bounds, lo)))
            }
            cursor = max(cursor, hi)
        }
        if bounds.timeIntervalSince(cursor) >= 1800 { result.append(.init(start: cursor, end: bounds)) }
        return result
    }
}
