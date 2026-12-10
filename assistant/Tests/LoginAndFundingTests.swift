import XCTest
import WebKit
import JavaScriptCore
@testable import SZUReservationAssistant

final class LoginAndFundingTests: XCTestCase {

    // MARK: - CAS password cipher (must match the official encrypt.js)

    func testCASPasswordCipherMatchesOfficialAlgorithm() throws {
        // Deterministic inputs so the assertion is a real regression guard:
        // plaintext = randomPrefix(64) + password, AES-128-CBC/PKCS7, key = salt, iv = iv.
        let salt = "n3gt7kwg9gOFlLlg"
        let prefix = String(repeating: "A", count: 64)
        let iv = "1234567890abcdef"
        let ciphertext = try CASPasswordCipher.encrypt(password: "Pa55word!", salt: salt, prefix: prefix, iv: iv)

        // Verified independently with: openssl enc -d -aes-128-cbc -K <salt hex> -iv <iv hex>
        XCTAssertEqual(
            ciphertext,
            "pEhnh9IllRcoTbZbbkPIZNW0nA3RVMWLrQYmDpyeF5uEkqXxds/9zyz9mMiqyJddbRgcl0UnZiBiNiGmfnJoanHCubw3XscOI3GhfmNcLUM="
        )

        let roundTrip = try AESCBCCipher.decryptBase64(ciphertextBase64: ciphertext, key: salt, iv: iv)
        XCTAssertEqual(roundTrip, prefix + "Pa55word!")
    }

    func testCASPasswordCipherFallsBackToPlaintextWithoutSalt() {
        XCTAssertEqual(CASPasswordCipher.encrypt(password: "secret", salt: ""), "secret")
    }

    // MARK: - IC RSA handshake

    func testRSAEncryptorStripsSubjectPublicKeyInfo() throws {
        // Independent 1024-bit public fixture matching the school response format.
        let spki = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCsOdtevS/EPkJ97ghCxiYr3TjdUaJ+NeGrJGgSQp7u/sxkLaAlqqUFEJSN0pQzxnlOGNY9A6K04EeVxWoO3aMgP1T5jMffbUvnG8jMxNH37XP8bNdgqDMxnH8eptG5lar9VlTUjaIAyxoYIJXKQvwmvaqKvqsL3h3MQIEiLYMuwwIDAQAB"
        let key = try RSAEncryptor.publicKey(fromSPKIBase64: spki)
        let blockSize = SecKeyGetBlockSize(key)
        XCTAssertEqual(blockSize, 128, "1024-bit RSA key expected")

        let cipher = try RSAEncryptor.encryptPKCS1Base64("fixture_password;fixture_nonce", spkiBase64: spki)
        let cipherBytes = Data(base64Encoded: cipher)
        XCTAssertEqual(cipherBytes?.count, blockSize, "PKCS#1 v1.5 output must fill the modulus")
        XCTAssertNotEqual(cipherBytes, Data(base64Encoded: spki), "ciphertext must not echo the key")
    }

    func testRSAEncryptorRejectsGarbage() {
        XCTAssertThrowsError(try RSAEncryptor.publicKey(fromSPKIBase64: "not-base64!!"))
    }

    // MARK: - Funding amount normalisation

    func testFundingAmountNormalisation() {
        XCTAssertEqual(SportsFundingSnapshot.normalizeAmount("12"), "12.00")
        XCTAssertEqual(SportsFundingSnapshot.normalizeAmount("12.5"), "12.50")
        XCTAssertEqual(SportsFundingSnapshot.normalizeAmount("¥ 1,234.50"), "1234.50")
        XCTAssertEqual(SportsFundingSnapshot.normalizeAmount("0"), "0.00")
        XCTAssertNil(SportsFundingSnapshot.normalizeAmount(""))
        XCTAssertNil(SportsFundingSnapshot.normalizeAmount("暂无"))
        XCTAssertNil(SportsFundingSnapshot.normalizeAmount("-3"))
    }

    func testFundingSnapshotStalenessAndAge() {
        let fresh = SportsFundingSnapshot(amount: "88.00", rawText: "88.00", source: .ehallVenueAccount)
        XCTAssertFalse(fresh.isStale)
        XCTAssertEqual(fresh.ageDescription, "刚刚")

        let old = SportsFundingSnapshot(
            amount: "88.00",
            rawText: "88.00",
            source: .manual,
            updatedAt: Date().addingTimeInterval(-13 * 3600)
        )
        XCTAssertTrue(old.isStale)
    }

    // MARK: - eHall identity parsing

    func testEhallIdentityParsing() {
        let html = """
        <script>
        var USERID = "fixture_user_001";
        var USER_INFO = {"userName":"示例同学","userId":"fixture_user_001"};
        </script>
        """
        let identity = EhallSessionProbe.parseIdentity(fromHTML: html)
        XCTAssertEqual(identity?.userId, "fixture_user_001")
        XCTAssertEqual(identity?.userName, "示例同学")

        XCTAssertNil(EhallSessionProbe.parseIdentity(fromHTML: "<html>login</html>"))
    }

    // MARK: - CAS error extraction

    func testCASErrorTipExtraction() {
        let html = #"<span id="showErrorTip" class="form-warn">该账号非常用账号或用户名密码有误</span>"#
        XCTAssertEqual(
            CASLoginClient.extractCASErrorTip(from: html),
            "该账号非常用账号或用户名密码有误"
        )
    }

    func testCASFormEncoding() {
        let encoded = CASLoginClient.formEncode([("username", "2023 0001"), ("password", "a+b&c")])
        XCTAssertEqual(encoded, "username=2023%200001&password=a%2Bb%26c")
    }

    // MARK: - One-tap library window

    @MainActor
    func testDefaultLibraryWindowHonoursRules() {
        let suiteName = "com.szu.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.defaultBookingMinutes = 120

        let manager = ReservationManager(
            libraryProvider: MockLibraryProvider { .normal },
            sportsProvider: MockSportsProvider { .normal },
            settings: settings,
            networkMonitor: NetworkMonitor(),
            authManager: AuthenticationManager(
                localStore: LocalSecretStore(
                    directory: FileManager.default.temporaryDirectory,
                    namespace: suiteName
                ),
                defaults: defaults
            )
        )

        let cabin = LibraryCabin(
            id: "1",
            name: "1号静音舱",
            floor: "三楼",
            categoryId: 1,
            categoryName: "静音舱",
            campus: .yuehai,
            spaceType: .silentPod,
            slots: [],
            minResvMinutes: 30,
            maxResvMinutes: 180
        )

        // Two-hour request inside a three-hour slot.
        let wide = LibraryTimeSlot(id: "a", startTime: "09:00", endTime: "12:00", status: .available)
        XCTAssertEqual(manager.defaultWindow(for: wide, cabin: cabin).start, "09:00")
        XCTAssertEqual(manager.defaultWindow(for: wide, cabin: cabin).end, "11:00")

        // Request exceeds the remaining slot length → clamp to the slot end.
        let narrow = LibraryTimeSlot(id: "b", startTime: "09:00", endTime: "09:45", status: .available)
        XCTAssertEqual(manager.defaultWindow(for: narrow, cabin: cabin).end, "09:45")

        // Request below the venue minimum → clamp up to the minimum.
        let shortCabin = LibraryCabin(
            id: "2",
            name: "2号静音舱",
            floor: "三楼",
            categoryId: 1,
            categoryName: "静音舱",
            campus: .yuehai,
            spaceType: .silentPod,
            slots: [],
            minResvMinutes: 60,
            maxResvMinutes: 60
        )
        XCTAssertEqual(manager.defaultWindow(for: wide, cabin: shortCabin).end, "10:00")
    }

    // MARK: - Local secret store round trip

    func testLocalSecretStoreRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SZU-Secrets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = LocalSecretStore(directory: tempDir, namespace: "unit-test")
        let json = #"{"campusCardNumber":"fixture_card","studentId":"fixture_user","password":"pw"}"#
        XCTAssertTrue(store.setValue(json, for: "cred"))
        XCTAssertEqual(store.value(for: "cred"), json)

        // A second store instance must read the same encrypted payload from disk.
        let reopened = LocalSecretStore(directory: tempDir, namespace: "unit-test")
        XCTAssertEqual(reopened.value(for: "cred"), json)

        // A different namespace derives a different key and must not decrypt the file.
        let other = LocalSecretStore(directory: tempDir, namespace: "other")
        XCTAssertNil(other.value(for: "cred"))

        store.setValue(nil, for: "cred")
        XCTAssertNil(store.value(for: "cred"))
    }

    // MARK: - Venue payment parsing (captured from the live payBookingInfo dialog)

    private let fixturePaymentDialogHTML = """
    <div><span style='width: 60%;display: inline-block;text-align: right;font-weight: bold;'>共需要支付:</span><span style='width: 40%;display: inline-block;text-align: center;'>10.0元</span></div><div><span style='width: 60%;'>可用余额合计:</span><span style='width: 40%;'>0.0元</span></div><div><span style='width: 60%;'>本次渠道支付金额:</span><span style='width: 40%;'>10.0元</span></div><div class='bh-col-md-12' id='dataForm'><form id='dianziForm' action='https://olepay.szu.edu.cn/Order/CreateOrder' method='post' target='_blank'> <input type='hidden' name='account' value='fixture_card' /><input type='hidden' name='praram1' value='ZFFS:YKT' /><input type='hidden' name='thirdorderid' value='fixture_order_001' /><input type='hidden' name='toaccount' value='1100130' /><input type='hidden' name='tranamt' value='1000' /><input type='hidden' name='sign' value='abc%2Bdef' /></form><form id='jingfeiForm' action='https://olepay.szu.edu.cn/Order/CreateOrder' method='post' target='_blank'> <input type='hidden' name='account' value='fixture_card' /><input type='hidden' name='praram1' value='ZFFS:TYJF' /><input type='hidden' name='toaccount' value='1100124' /><input type='hidden' name='tranamt' value='1000' /><input type='hidden' name='sign' value='xyz%3D' /></form></div>
    """

    func testPaymentAmountsIgnoreHtmlWidthAttributes() {
        // Regression: "width: 40%" used to be parsed as the amount (40 instead of 10).
        XCTAssertEqual(SportsPaymentService.firstNumber(after: "共需要支付", in: fixturePaymentDialogHTML), "10.0")
        XCTAssertEqual(SportsPaymentService.firstNumber(after: "可用余额合计", in: fixturePaymentDialogHTML), "0.0")
        XCTAssertEqual(SportsPaymentService.firstNumber(after: "本次渠道支付金额", in: fixturePaymentDialogHTML), "10.0")
    }

    func testPaymentChannelsParsedFromOfficialDialog() {
        let channels = SportsPaymentService.parseChannels(fromHTML: fixturePaymentDialogHTML)
        XCTAssertEqual(channels.count, 2)

        let card = channels.first { $0.kind == .campusCard }
        XCTAssertNotNil(card)
        XCTAssertEqual(card?.fields["toaccount"], "1100130")
        XCTAssertEqual(card?.fields["tranamt"], "1000")
        XCTAssertEqual(card?.fields["sign"], "abc+def", "percent-encoded signature must be decoded")
        XCTAssertEqual(card?.actionURL.host, "olepay.szu.edu.cn")

        let funding = channels.first { $0.kind == .sportsFunding }
        XCTAssertNotNil(funding)
        XCTAssertEqual(funding?.fields["toaccount"], "1100124")
    }

    func testRecommendedChannelPrefersSchoolFundingWhenSufficient() {
        let channels = SportsPaymentService.parseChannels(fromHTML: fixturePaymentDialogHTML)
        let poor = SportsPaymentQuote(totalText: "10.0", balanceText: "0.0", channelAmountText: "10.0", channels: channels)
        XCTAssertEqual(poor.recommendedChannel?.kind, .campusCard)

        let rich = SportsPaymentQuote(totalText: "10.0", balanceText: "25.0", channelAmountText: "0.0", channels: channels)
        XCTAssertEqual(rich.recommendedChannel?.kind, .sportsFunding)
    }

    func testPaymentPOSTCarriesEverySignedFieldOnce() throws {
        let card = try XCTUnwrap(SportsPaymentService.parseChannels(fromHTML: fixturePaymentDialogHTML).first { $0.kind == .campusCard })
        let request = try XCTUnwrap(SportsPaymentService.gatewayRequest(for: card))
        XCTAssertEqual(request.url?.absoluteString, "https://olepay.szu.edu.cn/Order/CreateOrder")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded; charset=UTF-8")
        let body = try XCTUnwrap(String(data: try XCTUnwrap(request.httpBody), encoding: .utf8))
        XCTAssertTrue(body.contains("sign=abc%2Bdef"))
        XCTAssertEqual(Set(body.components(separatedBy: "&").compactMap { $0.removingPercentEncoding }),
                       Set(card.fields.map { "\($0.key)=\($0.value)" }))
        XCTAssertEqual(SportsPaymentService.formBody(["WID": "A+B & C"]), "WID=A%2BB%20%26%20C")
    }

    func testPaymentOriginAndChannelRestrictions() throws {
        let card = try XCTUnwrap(SportsPaymentService.parseChannels(fromHTML: fixturePaymentDialogHTML).first { $0.kind == .campusCard })
        func channel(url: String, fields: [String:String]? = nil) -> SportsPaymentChannel {
            .init(kind: .campusCard, actionURL: URL(string: url)!, fields: fields ?? card.fields)
        }
        let official = "https://olepay.szu.edu.cn/Order/CreateOrder"
        XCTAssertNotNil(SportsPaymentService.gatewayRequest(for: channel(url: "https://olepay.szu.edu.cn:443/Order/CreateOrder")))
        for bad in ["http://olepay.szu.edu.cn/Order/CreateOrder", "https://example.org/Order/CreateOrder",
                    "https://olepay.szu.edu.cn:444/Order/CreateOrder", "https://user@olepay.szu.edu.cn/Order/CreateOrder",
                    "https://olepay.szu.edu.cn/Order/receipt", official + "?mode=preview", official + "#step"] {
            XCTAssertNil(SportsPaymentService.gatewayRequest(for: channel(url: bad)))
            XCTAssertTrue(SportsPaymentService.parseChannels(fromHTML: fixturePaymentDialogHTML.replacingOccurrences(of: official, with: bad)).isEmpty)
        }
        for (key, value) in [("sign", " "), ("praram1", "YKT"), ("toaccount","1100124"), ("tranamt", "10元")] {
            var fields = card.fields
            fields[key] = value
            XCTAssertNil(SportsPaymentService.gatewayRequest(for: channel(url: official, fields: fields)))
        }
        let otherPage = URL(string: "https://olepay.szu.edu.cn/Order/receipt")
        XCTAssertTrue(SportsPaymentService.gateway.allows(otherPage))
        XCTAssertFalse(PaymentGatewayPage.credentialPage.allows(otherPage))
    }

    func testPaymentAPIRejectsUnverifiedResponsesAndNeverForwardsBody() throws {
        let endpoint = URL(string: "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/sportVenue/payBookingInfo.do")!
        func response(_ status: Int, url: URL? = nil, location: String? = nil) -> HTTPURLResponse {
            HTTPURLResponse(url: url ?? endpoint, statusCode: status, httpVersion: "HTTP/1.1",
                            headerFields: location.map { ["Location": $0] })!
        }
        XCTAssertNoThrow(try SportsPaymentService.validate(response(200), expectedURL: endpoint))
        XCTAssertThrowsError(try SportsPaymentService.validate(response(401), expectedURL: endpoint)) {
            XCTAssertEqual($0 as? SportsPaymentError, .authExpired)
        }
        XCTAssertThrowsError(try SportsPaymentService.validate(response(302, location: "https://authserver.szu.edu.cn/authserver/login"), expectedURL: endpoint)) {
            XCTAssertEqual($0 as? SportsPaymentError, .authExpired)
        }
        XCTAssertThrowsError(try SportsPaymentService.validate(response(307, location: "https://example.org/continue"), expectedURL: endpoint))
        XCTAssertThrowsError(try SportsPaymentService.validate(response(200, url: URL(string: "https://example.org/")!), expectedURL: endpoint))
        var redirected = URLRequest(url: endpoint)
        redirected.httpMethod = "POST"
        redirected.httpBody = Data("WID=fixture".utf8)
        XCTAssertNil(CampusRedirectPolicy.stop.redirectedRequest(redirected))
    }

    @MainActor
    func testPaymentNetworkRulesCompileInWebKit() async throws {
        let identifier = "SZUPaymentFixture-" + UUID().uuidString
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        let rules = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: PaymentGatewayPage.networkRules)
        XCTAssertNotNil(rules)
        try await store.removeContentRuleList(forIdentifier: identifier)
    }

    @MainActor
    func testPaymentWebKitDelegateFillsOfficialFixtureAndRejectsOtherNavigation() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 700, height: 500), configuration: config)
        let status = PaymentStatusModel()
        let delegate = PaymentWebView.Coordinator(account: "fixture", password: "test", status: status)
        XCTAssertTrue(delegate.responds(to: NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")))
        XCTAssertTrue(delegate.responds(to: NSSelectorFromString("webView:decidePolicyForNavigationResponse:decisionHandler:")))
        view.navigationDelegate = delegate
        let url = URL(string: "https://olepay.szu.edu.cn/Order/CreateOrder")!
        view.loadSimulatedRequest(URLRequest(url: url), responseHTML: """
            <form><input id="txtaccount"><input id="txt_pwd" type="password"><input id="txtvalidate">
            <button type="button" onclick="window.activated=true">下一步</button></form>
            """)
        var fields: [String]?
        for _ in 0..<100 {
            fields = try? await view.evaluateJavaScript(
                "[txtaccount.value, txt_pwd.value, txtvalidate.value, String(!!window.activated)]"
            ) as? [String]
            if fields?.first == "fixture" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(fields, ["fixture", "test", "", "false"])
        view.load(URLRequest(url: URL(string: "data:text/html,offline")!))
        for _ in 0..<100 {
            if status.gatewayMessage != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(status.gatewayMessage, PaymentGatewayPage.blockedMessage)
        XCTAssertEqual(view.url, url)
    }

    func testPaymentAutofillLeavesActionsAndOtherAccountsAlone() throws {
        let setup = """
        var account = 'fixture', password = 'sample';
        var location = {href:'https://olepay.szu.edu.cn/Order/CreateOrder',pathname:'/Order/CreateOrder'};
        var window = this; window.top = window; window.addEventListener = () => {};
        var clicked = false;
        function URL(value) { return {origin:value.startsWith('https://olepay.szu.edu.cn/') ? 'https://olepay.szu.edu.cn':'https://example.org',username:'',password:''}; }
        class HTMLInputElement {
          constructor(type, form) { this.type = type; this.form = form; this.value = ''; }
          getClientRects() { return [1]; }
          click() { clicked = true; }
        }
        var form = {action:location.href,elements:[],submit:() => { clicked = true; }};
        var fields = {txtaccount:new HTMLInputElement('text',form),txt_pwd:new HTMLInputElement('password',form),txtvalidate:new HTMLInputElement('text',form)};
        var document = {baseURI:location.href,documentElement:{},getElementById:key => fields[key]};
        function getComputedStyle() { return {visibility:'visible'}; }
        class MutationObserver { observe() {} disconnect() {} }
        """
        for (change, expected) in [("", "sample"), ("form.action='https://example.org/form'", ""),
                                   ("fields.txtaccount.value='another'", ""), ("fields.txt_pwd.type='text'", ""),
                                   ("location.pathname='/Order/receipt'", ""), ("window.top={}", "")] {
            let context = try XCTUnwrap(JSContext())
            context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "JavaScript error") }
            context.evaluateScript(setup + "\n" + change + "\n;(function(){\n" + PaymentGatewayPage.fillFields + "\n})();")
            XCTAssertEqual(context.evaluateScript("fields.txt_pwd.value")?.toString(), expected)
            XCTAssertEqual(context.evaluateScript("clicked")?.toBool(), false)
            XCTAssertEqual(context.evaluateScript("fields.txtvalidate.value")?.toString(), "")
        }
    }

    func testPaymentErrorMessages() {
        XCTAssertEqual(SportsPaymentError.missingChannel.userMessage, "官方未返回可用的支付通道")
        XCTAssertEqual(SportsPaymentError.noUnpaidOrder.userMessage, "没有找到待支付订单")
    }
}
