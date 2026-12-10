import Foundation

/// One unpaid venue order as returned by `modules/myBooking/myBookingInfo.do`.
public struct SportsUnpaidOrder: Identifiable, Equatable, Sendable {
    public let id: String          // WID
    public let dhid: String        // 单号
    public let sportName: String
    public let venueName: String
    public let courtName: String
    public let timeRange: String
    public let submittedAt: String
    public let verifyType: String  // YY_WZF = 未支付
    public var dateText: String = ""

    public var isUnpaid: Bool { verifyType == "YY_WZF" }

    public var summary: String {
        [sportName, courtName].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// One payable channel offered by `sportVenue/payBookingInfo.do`.
public struct SportsPaymentChannel: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// 体育经费（学校发放的场地经费，`toaccount = 1100124`）
        case sportsFunding = "TYJF"
        /// 校园卡（一卡通）扣费，`toaccount = 1100130`
        case campusCard = "YKT"

        public var displayName: String {
            switch self {
            case .sportsFunding: return "体育经费"
            case .campusCard: return "校园卡"
            }
        }
    }

    public let kind: Kind
    public let actionURL: URL
    public let fields: [String: String]

    public var id: String { kind.rawValue }
}

/// The full quote shown by the official payment dialog.
public struct SportsPaymentQuote: Equatable, Sendable {
    public let totalText: String
    public let balanceText: String
    public let channelAmountText: String
    public let channels: [SportsPaymentChannel]

    public var totalValue: Decimal? { Decimal(string: totalText, locale: Locale(identifier: "en_US_POSIX")) }
    public var balanceValue: Decimal? { Decimal(string: balanceText, locale: Locale(identifier: "en_US_POSIX")) }

    /// The channel worth preselecting: use the school funding first when it covers the order.
    public var recommendedChannel: SportsPaymentChannel? {
        guard let totalValue, totalValue > 0, let balanceValue, balanceValue >= 0 else { return nil }
        if let funding = channels.first(where: { $0.kind == .sportsFunding }), balanceValue >= totalValue {
            return funding
        }
        return channels.first(where: { $0.kind == .campusCard })
    }
}

/// Everything the payment window needs, resolved ahead of time.
public struct SportsPaymentContext: Sendable {
    public let order: SportsUnpaidOrder
    public let quote: SportsPaymentQuote
    public let channel: SportsPaymentChannel
    public let account: String
    public let password: String
    public let owner: String
}

public enum SportsPaymentError: Error, Equatable, Sendable {
    case authExpired
    case noUnpaidOrder
    case invalidResponse(String)
    case missingChannel

    public var userMessage: String {
        switch self {
        case .authExpired: return "需要重新登录体育场馆"
        case .noUnpaidOrder: return "没有找到待支付订单"
        case .invalidResponse(let detail): return "支付信息解析失败（\(detail)）"
        case .missingChannel: return "官方未返回可用的支付通道"
        }
    }
}

public enum SportsPaymentState: Equatable, Sendable {
    case paid, unpaid, cancelled, unknown

    public var label: String {
        switch self {
        case .paid: "该订单已支付"
        case .unpaid: "学校订单仍为待支付"
        case .cancelled: "该订单已取消或失效"
        case .unknown: "暂未确认支付结果"
        }
    }
}

public protocol SportsPaymentProviding: Sendable {
    func unpaidOrders() async throws -> [SportsUnpaidOrder]
    func quote(for order: SportsUnpaidOrder) async throws -> SportsPaymentQuote
    func paymentState(orderID: String) async -> SportsPaymentState
}
