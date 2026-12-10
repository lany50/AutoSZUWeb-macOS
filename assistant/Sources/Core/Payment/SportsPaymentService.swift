import Foundation

/// Talks to the official venue-payment endpoints discovered from the live
/// `lwSzuCgyy` application:
///
/// ```
/// POST modules/myBooking/myBookingInfo.do     → rows (SFZF / VERIFY_TYPE / WID / DHID …)
/// POST sportVenue/payBookingInfo.do  WID=…    → { content: "<两段表单>", tksyje, … }
///      content 内嵌两个 <form>，都指向 https://olepay.szu.edu.cn/Order/CreateOrder
///      · praram1=ZFFS:TYJF  → 体育经费（toaccount 1100124）
///      · praram1=ZFFS:YKT   → 校园卡（toaccount 1100130）
///      每个表单带服务端签名 sign，因此必须用官方返回的原值原样提交。
/// ```
public final class SportsPaymentService: SportsPaymentProviding {
    public static let shared = SportsPaymentService()

    private let baseURL = "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy"
    private let session: URLSession
    private let userAgent = EhallSessionProbe.userAgent

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Orders

    private func orderRows() async throws -> [[String: Any]] {
        let data = try await post("\(baseURL)/modules/myBooking/myBookingInfo.do", body: "pageSize=50&pageNumber=1")
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let data = root["datas"] as? [String: Any], let table = data["myBookingInfo"] as? [String: Any],
              let rows = table["rows"] as? [[String: Any]] else {
            throw SportsPaymentError.invalidResponse("未取得预约列表")
        }
        return rows
    }

    private static func field(_ row: [String: Any], _ key: String) -> String {
        ((row[key] as? String) ?? (row[key] as? NSNumber)?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func state(of row: [String: Any]) -> SportsPaymentState {
        let status = field(row, "YYZT"), verification = field(row, "VERIFY_TYPE")
        if ["CG_QX", "CG_WY"].contains(status) || verification == "QX_WZF" { return .cancelled }
        if field(row, "SFZF") == "1", verification != "YY_WZF" { return .paid }
        if field(row, "SFZF") == "0", verification == "YY_WZF" { return .unpaid }
        return .unknown
    }

    public func unpaidOrders() async throws -> [SportsUnpaidOrder] {
        try await orderRows().compactMap { row in
            let id = Self.field(row, "WID")
            guard !id.isEmpty, Self.state(of: row) == .unpaid else { return nil }
            return SportsUnpaidOrder(id: id, dhid: Self.field(row, "DHID"), sportName: Self.field(row, "XMDM_DISPLAY"),
                venueName: Self.field(row, "CGDM_DISPLAY"), courtName: Self.field(row, "CDWID_DISPLAY"),
                timeRange: Self.field(row, "YYSJD").isEmpty ? Self.field(row, "KYYSJD") : Self.field(row, "YYSJD"),
                submittedAt: Self.field(row, "CJSJ"), verifyType: Self.field(row, "VERIFY_TYPE"), dateText: Self.field(row, "YYRQ"))
        }
    }

    // MARK: - Quote

    public func quote(for order: SportsUnpaidOrder) async throws -> SportsPaymentQuote {
        let data = try await post("\(baseURL)/sportVenue/payBookingInfo.do", body: Self.formBody(["WID": order.id]))
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SportsPaymentError.invalidResponse("支付信息不是 JSON")
        }
        if let code = root["code"] as? String, code != "0" {
            throw SportsPaymentError.invalidResponse("code \(code)")
        }
        guard let content = root["content"] as? String, !content.isEmpty else {
            throw SportsPaymentError.invalidResponse("缺少支付表单")
        }

        return try Self.parseQuote(content)
    }

    static func parseQuote(_ content: String) throws -> SportsPaymentQuote {
        let channels = Self.parseChannels(fromHTML: content)
        guard !channels.isEmpty else { throw SportsPaymentError.missingChannel }

        guard let total = firstNumber(after: "共需要支付", in: content), (Double(total) ?? 0) > 0,
              let balance = firstNumber(after: "可用余额合计", in: content),
              let channelAmount = firstNumber(after: "本次渠道支付金额", in: content) else {
            throw SportsPaymentError.invalidResponse("金额无法核实，请在学校官网核对")
        }
        return SportsPaymentQuote(totalText: total, balanceText: balance, channelAmountText: channelAmount, channels: channels)
    }

    static let gateway = CampusWebPage("https://olepay.szu.edu.cn", directory: "/")
    private static let createOrder = CampusWebPage("https://olepay.szu.edu.cn", paths: ["/Order/CreateOrder"])

    private static func allows(_ channel: SportsPaymentChannel) -> Bool {
        let fields = channel.fields
        let receiver = channel.kind == .sportsFunding ? "1100124" : "1100130"
        guard createOrder.allows(channel.actionURL),
              channel.actionURL.query == nil, channel.actionURL.fragment == nil,
              fields["praram1"] == "ZFFS:\(channel.kind.rawValue)", fields["toaccount"] == receiver,
              let signature = fields["sign"], !signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let amount = fields["tranamt"], !amount.isEmpty,
              amount.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
        return true
    }

    /// Open the signed order on the school's gateway. The gateway requires a separate human confirmation.
    static func gatewayRequest(for channel: SportsPaymentChannel) -> URLRequest? {
        guard allows(channel) else { return nil }
        var request = URLRequest(url: channel.actionURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(formBody(channel.fields).utf8)
        return request
    }

    static func formBody(_ fields: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escape(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: allowed)! }
        return fields.sorted { $0.key < $1.key }
            .map { "\(escape($0.key))=\(escape($0.value))" }.joined(separator: "&")
    }

    // MARK: - Verification

    public func paymentState(orderID: String) async -> SportsPaymentState {
        guard !orderID.isEmpty, let rows = try? await orderRows(),
              let row = rows.first(where: { Self.field($0, "WID") == orderID }) else { return .unknown }
        return Self.state(of: row)
    }

    // MARK: - Parsing helpers

    static func parseChannels(fromHTML html: String) -> [SportsPaymentChannel] {
        let pattern = #"<form[^>]*action='([^']+)'[^>]*>([\s\S]*?)</form>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var channels: [SportsPaymentChannel] = []

        for match in regex.matches(in: html, options: [], range: range) {
            guard match.numberOfRanges >= 3,
                  let actionRange = Range(match.range(at: 1), in: html),
                  let innerRange = Range(match.range(at: 2), in: html),
                  let actionURL = URL(string: String(html[actionRange])) else { continue }
            let fields = parseHiddenInputs(fromHTML: String(html[innerRange]))
            guard let param = fields["praram1"], param.hasPrefix("ZFFS:"),
                  let kind = SportsPaymentChannel.Kind(rawValue: String(param.dropFirst(5))) else { continue }
            let channel = SportsPaymentChannel(kind: kind, actionURL: actionURL, fields: fields)
            if allows(channel) { channels.append(channel) }
        }
        return channels
    }

    static func parseHiddenInputs(fromHTML html: String) -> [String: String] {
        let pattern = #"<input[^>]*name='([^']+)'[^>]*value='([^']*)'"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [:] }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var fields: [String: String] = [:]
        for match in regex.matches(in: html, options: [], range: range) {
            guard match.numberOfRanges >= 3,
                  let nameRange = Range(match.range(at: 1), in: html),
                  let valueRange = Range(match.range(at: 2), in: html) else { continue }
            let rawValue = String(html[valueRange])
            fields[String(html[nameRange])] = rawValue.removingPercentEncoding ?? rawValue
        }
        return fields
    }

    /// Pulls the first decimal number that follows a label inside the dialog HTML.
    ///
    /// The markup interleaves `width: 40%` style attributes between the label and the value, so
    /// tags are stripped before matching — otherwise "40" was mistaken for the amount.
    static func firstNumber(after label: String, in html: String) -> String? {
        guard let labelRange = html.range(of: label) else { return nil }
        let tail = String(html[labelRange.upperBound...].prefix(400))
        let withoutTags = tail.replacingOccurrences(
            of: "<[^>]*>",
            with: " ",
            options: .regularExpression
        )
        let visible = withoutTags.replacingOccurrences(of: "&nbsp;", with: " ")
        let pattern = #"^[\s:：¥￥]*([0-9]+(?:\.[0-9]{1,2})?)\s*元"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(visible.startIndex..<visible.endIndex, in: visible)
        guard let match = regex.firstMatch(in: visible, options: [], range: range),
              let numberRange = Range(match.range(at: 1), in: visible) else { return nil }
        return String(visible[numberRange])
    }

    // MARK: - HTTP

    private func post(_ urlString: String, body: String) async throws -> Data {
        guard let url = URL(string: urlString), CampusWebPage.sports.allows(url) else {
            throw SportsPaymentError.invalidResponse("地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("\(baseURL)/index.do?t_s=1705628616858", forHTTPHeaderField: "Referer")
        request.httpBody = body.data(using: .utf8)
        if let cookie = await CookieBridge.mergedCookieHeader(for: url), !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: CampusRedirectPolicy.stop)
        } catch {
            throw SportsPaymentError.invalidResponse("网络错误")
        }
        guard let http = response as? HTTPURLResponse else {
            throw SportsPaymentError.invalidResponse("无效响应")
        }
        try Self.validate(http, expectedURL: url)
        return data
    }

    static func validate(_ response: HTTPURLResponse, expectedURL: URL) throws {
        guard response.url == expectedURL, CampusWebPage.sports.allows(expectedURL) else {
            throw SportsPaymentError.invalidResponse("支付接口地址不符")
        }
        if (300..<400).contains(response.statusCode),
           let location = response.value(forHTTPHeaderField: "Location"),
           let redirect = URL(string: location, relativeTo: expectedURL)?.absoluteURL,
           CampusWebPage.cas.allows(redirect) {
            throw SportsPaymentError.authExpired
        }
        if response.statusCode == 401 || response.statusCode == 403 { throw SportsPaymentError.authExpired }
        guard (200..<300).contains(response.statusCode) else {
            throw SportsPaymentError.invalidResponse("学校支付接口返回 HTTP \(response.statusCode)")
        }
        if response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/html") == true {
            throw SportsPaymentError.authExpired
        }
    }
}
