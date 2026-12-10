import Foundation

enum CommunitySpaceKind: String, CaseIterable, Identifiable, Sendable {
    case music = "共享琴房"
    case interview = "网络面试间"
    case meeting = "共享会议室"
    case wellbeing = "心晴小屋"
    var id: Self { self }
}

/// A directory entry observed in the student affairs portal. Local identifiers are not booking IDs.
struct CommunitySpace: Identifiable, Equatable, Sendable {
    let community: String
    let kind: CommunitySpaceKind
    let number: Int?
    let hasPiano: Bool?

    var id: String { community + shortName }
    var shortName: String { kind.rawValue + (number.map(String.init) ?? "") }
    var pianoLabel: String? { hasPiano.map { $0 ? "有钢琴" : "无钢琴" } }
    var name: String { community + shortName + (pianoLabel.map { "（\($0)）" } ?? "") }

    /// Confirmed by the school directory. Keep these external identifiers independent of display order.
    let venueID: Int
    var officialDetailURL: URL? {
        URL(string: "http://swzx.szu.edu.cn/#/pages/booth/szu-booth-rule?id=\(venueID)")
    }
}

enum CommunitySpaceCatalog {
    static let officialListURL = URL(string: "http://swzx.szu.edu.cn/#/pages/booth/szu-booth-list")!
    static let communities = ["时光社区", "文山湖社区", "沧海社区"]
    static let verifiedOn = "2026-12-10"

    // Mirrors the order and names on the school list. This is not a live availability cache.
    static let all: [CommunitySpace] = {
        func rooms(_ community: String, _ kind: CommunitySpaceKind, _ ids: ClosedRange<Int>) -> [CommunitySpace] {
            ids.enumerated().map { CommunitySpace(community: community, kind: kind, number: $0.offset + 1, hasPiano: nil, venueID: $0.element) }
        }
        func wellbeing(_ community: String, id: Int) -> CommunitySpace {
            CommunitySpace(community: community, kind: .wellbeing, number: nil, hasPiano: nil, venueID: id)
        }
        let music = (1...3).map { CommunitySpace(community: "时光社区", kind: .music, number: $0, hasPiano: $0 <= 2, venueID: $0) }
        return music + rooms("时光社区", .interview, 4...6)
            + rooms("文山湖社区", .meeting, 7...8) + [wellbeing("文山湖社区", id: 9)]
            + rooms("沧海社区", .meeting, 10...11) + rooms("沧海社区", .interview, 12...14) + [wellbeing("沧海社区", id: 15)]
    }()

    static func results(community: String? = nil, kind: CommunitySpaceKind? = nil, query: String = "") -> [CommunitySpace] {
        let ids = Set(CommunityDirectoryRow.results(in: all.map(CommunityDirectoryRow.init),
                                                      community: community, kind: kind?.rawValue, query: query).map(\.id))
        return all.filter { ids.contains($0.venueID) }
    }
}

struct CommunityDirectoryRow: Identifiable {
    struct Group: Hashable { let campus, community: String }
    let id: Int
    let name: String
    let group: Group
    let typeName: String
    let venue: CommunityVenue?

    init(_ source: CommunityVenue) {
        id = source.id
        name = source.name
        typeName = source.typeName.isEmpty ? "其他类型" : source.typeName
        group = Group(campus: Self.qualified(source.campus, suffix: "校区", fallback: "未标注校区"),
                      community: Self.qualified(source.community, suffix: "社区", fallback: "未标注社区"))
        venue = source
    }
    init(_ source: CommunitySpace) {
        id = source.venueID
        name = source.name
        typeName = source.kind.rawValue
        group = Group(campus: "粤海校区", community: source.community)
        venue = nil
    }
    private static func qualified(_ name: String, suffix: String, fallback: String) -> String {
        if name.isEmpty { return fallback }
        return name.hasSuffix(suffix) ? name : name + suffix
    }
    var pianoLabel: String? {
        if name.contains("无钢琴") { return "无钢琴" }
        if name.contains("有钢琴") { return "有钢琴" }
        return nil
    }
    var shortName: String {
        var short = name.hasPrefix(group.community) ? String(name.dropFirst(group.community.count)) : name
        if let pianoLabel {
            for suffix in ["（" + pianoLabel + "）", "(" + pianoLabel + ")"] where short.hasSuffix(suffix) {
                short.removeLast(suffix.count)
            }
        }
        return short.isEmpty ? name : short
    }
    var symbol: String {
        if typeName.contains("琴") { return "music.note" }
        if typeName.contains("面试") { return "video" }
        if typeName.contains("会议") { return "person.3" }
        if typeName.contains("心晴") { return "leaf" }
        return "building.2"
    }

    static func results(in rows: [Self], community: String? = nil, kind: String? = nil, query: String = "") -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return rows.filter { row in
            (community == nil || community == row.group.community) && (kind == nil || kind == row.typeName) &&
            terms.allSatisfy { (row.group.campus + row.group.community + row.typeName + row.name).localizedStandardContains(String($0)) }
        }
    }
}
