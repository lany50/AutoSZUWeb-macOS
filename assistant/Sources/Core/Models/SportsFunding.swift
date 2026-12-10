import Foundation

/// Where a 体育经费 / 场馆余额 number came from. The UI always shows the source so a number is
/// never presented as authoritative when it is not.
public enum SportsFundingSource: String, Codable, Sendable, CaseIterable {
    /// `lwSzuCgyy → modules/myBooking/getSelfMoney.do` (`ZJE`), the venue account balance.
    case ehallVenueAccount
    /// Scraped from the official campus-card portal (`ecard.szu.edu.cn`) after a manual login.
    case ecardPortal
    /// Typed in by the user as a cross-check.
    case manual

    public var displayName: String {
        switch self {
        case .ehallVenueAccount: return "体育场馆账户"
        case .ecardPortal: return "校园卡门户"
        case .manual: return "手动填写"
        }
    }

    public var shortTag: String {
        switch self {
        case .ehallVenueAccount: return "场馆"
        case .ecardPortal: return "校园卡"
        case .manual: return "手动"
        }
    }
}

public struct SportsFundingSnapshot: Codable, Sendable, Equatable {
    public let amount: String
    public let rawText: String
    public let source: SportsFundingSource
    public let updatedAt: Date

    public init(amount: String, rawText: String, source: SportsFundingSource, updatedAt: Date = Date()) {
        self.amount = amount
        self.rawText = rawText
        self.source = source
        self.updatedAt = updatedAt
    }

    public var numericValue: Double? {
        Double(amount)
    }

    public var isStale: Bool {
        Date().timeIntervalSince(updatedAt) > 12 * 3600
    }

    public var ageDescription: String {
        let seconds = max(0, Date().timeIntervalSince(updatedAt))
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前" }
        return "\(Int(seconds / 86_400)) 天前"
    }

    /// Normalises `12`, `12.5`, `¥12.50`, `12.50元` to a two-decimal string.
    public static func normalizeAmount(_ raw: String) -> String? {
        let cleaned = raw
            .replacingOccurrences(of: "¥", with: "")
            .replacingOccurrences(of: "￥", with: "")
            .replacingOccurrences(of: "元", with: "")
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(cleaned), value.isFinite, value >= 0, value < 10_000_000 else {
            return nil
        }
        return String(format: "%.2f", value)
    }
}
