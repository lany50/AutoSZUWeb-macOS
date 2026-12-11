import XCTest
@testable import SZUReservationAssistant

final class ReservationManagerTests: XCTestCase {
    private var tempCacheDir: URL!

    override func setUpWithError() throws {
        tempCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SZUReservationTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempCacheDir {
            try? FileManager.default.removeItem(at: tempCacheDir)
        }
    }

    @MainActor
    private func makeIsolatedAuthManager(suiteName: String, defaults: UserDefaults) -> AuthenticationManager {
        AuthenticationManager(
            localStore: LocalSecretStore(
                directory: tempCacheDir ?? FileManager.default.temporaryDirectory,
                namespace: suiteName
            ),
            defaults: defaults
        )
    }

    @MainActor
    func testLibraryFailureDoesNotDisruptSportsModule() async {
        let suiteName = "com.szu.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.librarySimulation = .campusNetworkRequired
        settings.sportsSimulation = .normal

        let libraryProvider = MockLibraryProvider { .campusNetworkRequired }
        let sportsProvider = MockSportsProvider { .normal }
        let manager = ReservationManager(
            libraryProvider: libraryProvider,
            sportsProvider: sportsProvider,
            settings: settings,
            networkMonitor: NetworkMonitor(),
            authManager: makeIsolatedAuthManager(suiteName: suiteName, defaults: defaults),
            cacheManager: CacheManager(directoryURL: tempCacheDir)
        )

        await manager.refreshAll()

        XCTAssertEqual(manager.libraryState.errorKind, .campusNetworkRequired)
        XCTAssertNil(manager.libraryState.payload)

        guard case .loaded(let sportsSnapshot, _, let source) = manager.sportsState else {
            return XCTFail("Expected sportsState to be .loaded independently of library failure")
        }
        XCTAssertTrue(source.isMock)
        XCTAssertTrue(sportsSnapshot.isMockData)
        XCTAssertFalse(sportsSnapshot.slots.isEmpty)

        guard case .stale(let items, _, _, let reason) = manager.myReservationsState else {
            return XCTFail("Expected partial failure in myReservationsState to surface as .stale")
        }
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.system, .sports)
        XCTAssertTrue(reason.contains("图书馆"))
    }

    @MainActor
    func testAuthExpiryMarksAuthManagerAndDoesNotShowNoAvailability() async {
        let suiteName = "com.szu.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        let auth = makeIsolatedAuthManager(suiteName: suiteName, defaults: defaults)
        auth.saveSportsSession(identity: SportsUserIdentity(userId: "fixture_student", userName: "测试"))

        let manager = ReservationManager(
            libraryProvider: MockLibraryProvider { .normal },
            sportsProvider: MockSportsProvider { .authExpired },
            settings: settings,
            networkMonitor: NetworkMonitor(),
            authManager: auth,
            cacheManager: CacheManager(directoryURL: tempCacheDir)
        )

        await manager.refreshSports()

        XCTAssertEqual(manager.sportsState.errorKind, .authExpired)
        XCTAssertEqual(auth.sportsAuthStatus, .expired)
        XCTAssertEqual(auth.libraryAuthStatus, .notSignedIn)
    }

    @MainActor
    func testStalenessEvaluationTransitionsLoadedToStale() async {
        let suiteName = "com.szu.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        let manager = ReservationManager(
            libraryProvider: MockLibraryProvider { .normal },
            sportsProvider: MockSportsProvider { .normal },
            settings: settings,
            networkMonitor: NetworkMonitor(),
            authManager: makeIsolatedAuthManager(suiteName: suiteName, defaults: defaults),
            cacheManager: CacheManager(directoryURL: tempCacheDir)
        )

        await manager.refreshLibrary()
        guard let updatedAt = manager.libraryState.lastUpdatedAt else {
            return XCTFail("Expected lastUpdatedAt after refresh")
        }

        manager.evaluateStaleness(now: updatedAt.addingTimeInterval(20 * 60), maxAge: 15 * 60)

        if case .stale(let data, _, let source, _) = manager.libraryState {
            XCTAssertTrue(data.isMockData)
            XCTAssertTrue(source.isMock)
        } else {
            XCTFail("Expected libraryState to transition to .stale after maxAge")
        }
    }

    func testLibraryDeepLinkURLsCampusVsOffCampusProxy() {
        let cabin = LibraryCabin(
            id: "test-cabin",
            name: "南馆三楼静音舱 S301",
            floor: "3F",
            categoryId: 100570809,
            categoryName: "三楼静音舱（南馆）",
            campus: .yuehai,
            spaceType: .silentPod,
            slots: []
        )

        XCTAssertEqual(
            cabin.officialReservationURL(useOffCampusProxy: false).absoluteString,
            "http://172.31.3.96:81/#/ic/researchSpace/2/100570809/1"
        )
        XCTAssertEqual(
            cabin.officialReservationURL(useOffCampusProxy: true).absoluteString,
            "http://p81-172.31.3.96.ezproxy.lib.szu.edu.cn/#/ic/researchSpace/2/100570809/1"
        )
    }

    func testCacheManagerRoundTripAndStaleness() throws {
        let cache = CacheManager(directoryURL: tempCacheDir)
        let savedTime = Date(timeIntervalSince1970: 1_700_000_000)
        try cache.save(["S301", "S302"], forKey: "sample/key", savedAt: savedTime)

        let loaded = cache.load([String].self, forKey: "sample/key")
        XCTAssertEqual(loaded?.value, ["S301", "S302"])
        XCTAssertFalse(loaded?.isStale(referenceDate: savedTime.addingTimeInterval(60), maxAge: 300) ?? true)
        XCTAssertTrue(loaded?.isStale(referenceDate: savedTime.addingTimeInterval(600), maxAge: 300) ?? false)
    }

    @MainActor
    func testCredentialErrorHaltsAutoReloginToPreventAccountLockout() async throws {
        let suiteName = "com.szu.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.autoLoginEnabled = true
        let auth = makeIsolatedAuthManager(suiteName: suiteName, defaults: defaults)
        try auth.saveCredentials(StoredCampusCredentials(campusCardNumber: "fixture_card", studentId: "fixture_student", password: "wrong"))
        defer { auth.clearCredentials() }

        let stubAutoLogin = CountingAutoLoginStub(
            libraryResult: .credentialError("用户名或密码错误"),
            sportsResult: .captchaRequired("需要验证码")
        )

        let manager = ReservationManager(
            libraryProvider: MockLibraryProvider { .authExpired },
            sportsProvider: MockSportsProvider { .normal },
            settings: settings,
            networkMonitor: NetworkMonitor(),
            authManager: auth,
            cacheManager: CacheManager(directoryURL: tempCacheDir),
            autoLoginService: stubAutoLogin
        )

        await manager.refreshLibrary()
        XCTAssertEqual(stubAutoLogin.libraryCallCount, 1)
        XCTAssertEqual(manager.autoLoginHaltedReason, "用户名或密码错误")

        // Second refresh must NOT retry auto-login once halted
        await manager.refreshLibrary()
        XCTAssertEqual(stubAutoLogin.libraryCallCount, 1)
    }

    @MainActor
    func testTemporaryLibraryErrorsKeepLastSessionAndReadOnlySchedule() async throws {
        let suite = "szu.test.library-network." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let auth = makeIsolatedAuthManager(suiteName: suite, defaults: defaults)
        try auth.saveCredentials(.init(campusCardNumber: "fixture", studentId: "student", password: "demo"))
        auth.saveLibrarySession(token: "current", accountHint: "示例", accNo: 7)
        let settings = SettingsStore(defaults: defaults)
        settings.autoLoginEnabled = true
        let login = CountingAutoLoginStub(libraryResult: .failed("意外重登"), sportsResult: .failed("意外重登"))
        let provider = IntermittentLibrary()
        let manager = ReservationManager(libraryProvider: provider, sportsProvider: MockSportsProvider { .normal },
            settings: settings, networkMonitor: NetworkMonitor(), authManager: auth,
            cacheManager: CacheManager(directoryURL: tempCacheDir), autoLoginService: login)
        await manager.refreshLibrary()
        for error in [ProviderError.networkUnavailable("断网"), .serverError(code: "503", message: "服务维护"), .parseError("无效响应")] {
            await provider.set(error)
            await manager.refreshLibrary()
            XCTAssertEqual(manager.libraryState.errorKind, error.kind)
            XCTAssertNotNil(manager.libraryState.payload)
            XCTAssertNotNil(manager.libraryState.lastUpdatedAt)
            XCTAssertFalse(manager.libraryCanSubmit)
            XCTAssertEqual(auth.libraryAuthStatus, .signedIn(accountHint: "示例"))
        }
        await provider.set(nil)
        await manager.refreshLibrary()
        XCTAssertTrue(manager.libraryCanSubmit)
        XCTAssertEqual(auth.readLibraryToken(), "current")
        XCTAssertEqual(login.libraryCallCount, 0)
    }

    @MainActor
    func testSilentAutoReloginRecoversOnFirstAuthExpired() async throws {
        let suiteName = "com.szu.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.autoLoginEnabled = true
        let auth = makeIsolatedAuthManager(suiteName: suiteName, defaults: defaults)
        try auth.saveCredentials(StoredCampusCredentials(campusCardNumber: "fixture_card", studentId: "fixture_student", password: "ok"))
        defer { auth.clearCredentials() }

        let stubAutoLogin = CountingAutoLoginStub(
            libraryResult: .librarySucceeded(CapturedLibrarySession(token: "fresh-tok", accNo: 123, displayName: "测试", usedOffCampusProxy: false)),
            sportsResult: .sportsSucceeded(SportsUserIdentity(userId: "fixture_student", userName: "测试"))
        )

        let flipProvider = FailOnceLibraryProvider()
        let manager = ReservationManager(
            libraryProvider: flipProvider,
            sportsProvider: MockSportsProvider { .normal },
            settings: settings,
            networkMonitor: NetworkMonitor(),
            authManager: auth,
            cacheManager: CacheManager(directoryURL: tempCacheDir),
            autoLoginService: stubAutoLogin
        )

        await manager.refreshLibrary()

        XCTAssertEqual(stubAutoLogin.libraryCallCount, 1)
        XCTAssertEqual(auth.libraryAuthStatus, .signedIn(accountHint: "测试"))
        if case .loaded = manager.libraryState {
            // recovered cleanly
        } else {
            XCTFail("Expected libraryState to recover to .loaded after silent auto-relogin")
        }
    }
}

@MainActor
private final class CountingAutoLoginStub: AutoLoginServicing {
    let libraryResult: AutoLoginResult
    let sportsResult: AutoLoginResult
    var libraryCallCount = 0
    var sportsCallCount = 0

    init(libraryResult: AutoLoginResult, sportsResult: AutoLoginResult) {
        self.libraryResult = libraryResult
        self.sportsResult = sportsResult
    }

    func autoLoginLibrary(credentials: StoredCampusCredentials, useOffCampusProxy: Bool) async -> AutoLoginResult {
        libraryCallCount += 1
        return libraryResult
    }

    func autoLoginSports(credentials: StoredCampusCredentials) async -> AutoLoginResult {
        sportsCallCount += 1
        return sportsResult
    }
}

private final class FailOnceLibraryProvider: LibraryProviderProtocol, @unchecked Sendable {
    let sourceKind: DataSourceKind = .live
    private var didFailOnce = false

    func fetchSchedule(campus: Campus, date: Date, categoryId: Int?) async throws -> LibraryScheduleSnapshot {
        if !didFailOnce {
            didFailOnce = true
            throw ProviderError.authExpired("expired")
        }
        return LibraryScheduleSnapshot(campus: campus, date: date, categories: [], cabins: [], isMockData: false)
    }

    func fetchMyReservations() async throws -> [MyReservationItem] { [] }
    func submitReservation(_ request: LibraryBookingRequest) async throws -> BookingSubmitResult {
        BookingSubmitResult(message: "ok")
    }
}

private actor IntermittentLibrary: LibraryProviderProtocol {
    nonisolated let sourceKind: DataSourceKind = .live
    private var error: ProviderError?
    func set(_ error: ProviderError?) { self.error = error }
    func fetchSchedule(campus: Campus, date: Date, categoryId: Int?) async throws -> LibraryScheduleSnapshot {
        if let error { throw error }
        return .init(campus: campus, date: date, categories: [], cabins: [], isMockData: false)
    }
    func fetchMyReservations() async throws -> [MyReservationItem] { [] }
    func submitReservation(_ request: LibraryBookingRequest) async throws -> BookingSubmitResult {
        XCTFail("此测试只读"); throw ProviderError.parseError("unexpected")
    }
}
