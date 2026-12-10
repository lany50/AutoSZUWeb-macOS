import AppKit
import CryptoKit
import Foundation
import Observation

/// Coordinates Library and Sports providers independently so failure, auth expiry, or
/// campus-network issues in one system never disrupt the other.
@MainActor
@Observable
public final class ReservationManager {
    public private(set) var libraryState: DataLoadState<LibraryScheduleSnapshot> = .idle
    public private(set) var sportsState: DataLoadState<SportsScheduleSnapshot> = .idle
    public private(set) var myReservationsState: DataLoadState<[MyReservationItem]> = .idle

    public private(set) var isAutoLoggingIn: Bool = false
    public private(set) var autoLoginStatusMessage: String? = nil
    public private(set) var autoLoginHaltedReason: String? = nil

    /// Lightweight result banner shown over the panel after a one-tap booking attempt.
    public private(set) var bookingToast: BookingToast? = nil
    public private(set) var isRefreshingLibrary = false
    public private(set) var isRefreshingSports = false
    public private(set) var isRefreshingReservations = false

    /// 待支付的体育订单（未支付 45 分钟后系统会自动取消，所以要一直显示提醒）。
    public private(set) var unpaidSportsOrders: [SportsUnpaidOrder] = []
    public private(set) var autoPaymentOrderID: String?
    public private(set) var requestPaymentSelection = false
    private var unpaidRevision = 0
    private var paymentOwner: String?
    private let paymentService: any SportsPaymentProviding
    private var historyBySource: [ReservationSystemKind: CachedEntry<[MyReservationItem]>] = [:]
    private var historyOwners: [ReservationSystemKind: String] = [:]
    private var needsHistoryRefresh = false
    public private(set) var staleReservationSources: Set<ReservationSystemKind> = []
    public private(set) var paymentStatusMessage: String? = nil
    /// True when the campus SSO asked for 企业微信 / 短信 二次验证.
    public private(set) var needsSecondFactor = false

    public var selectedLibraryCampus: Campus
    public var selectedLibraryDate: Date = Calendar.current.startOfDay(for: Date())
    public var selectedLibraryCategoryId: Int? = nil

    public var selectedSportsCampus: Campus
    public var selectedSportsDate: Date = Calendar.current.startOfDay(for: Date())
    public var selectedSportType: String = "全部"
    public var selectedSportsBookingMode: SportsBookingMode = .package
    public var selectedSportsTimeRange: String? = nil
    public var selectedVenueName: String = "全部"

    var libraryBrowsing = LibraryBrowsingState()
    var sportsBrowsing = SportsBrowsingState()

    var libraryQuery: LibraryQuery {
        LibraryQuery(campus: selectedLibraryCampus, date: Calendar.current.startOfDay(for: selectedLibraryDate), category: selectedLibraryCategoryId)
    }
    var sportsQuery: SportsQuery {
        SportsQuery(campus: selectedSportsCampus, date: Calendar.current.startOfDay(for: selectedSportsDate),
                    sport: selectedSportType, mode: selectedSportsBookingMode, time: selectedSportsTimeRange)
    }

    private var libraryResultQuery: LibraryQuery?
    private var sportsResultQuery: SportsQuery?
    private(set) var sportsConditionNote: String?
    @ObservationIgnored private var libraryFetch: (query: LibraryQuery, task: Task<Void, Never>)?
    @ObservationIgnored private var sportsFetch: (query: SportsQuery, task: Task<Void, Never>)?
    private(set) var isSubmittingLibrary = false
    private(set) var isSubmittingSports = false

    var libraryCanSubmit: Bool {
        guard libraryResultQuery == libraryQuery, case .loaded(_, let updated, _) = libraryState else { return false }
        return !isSubmittingLibrary && Date().timeIntervalSince(updated) < Self.defaultStaleAge
    }
    var sportsCanSubmit: Bool {
        guard sportsResultQuery == sportsQuery, case .loaded(_, let updated, _) = sportsState else { return false }
        return !isSubmittingSports && Date().timeIntervalSince(updated) < Self.defaultStaleAge
    }

    public let settings: SettingsStore
    public let networkMonitor: NetworkMonitor
    public let authManager: AuthenticationManager
    public let cacheManager: CacheManager
    public let notificationManager: NotificationManager
    public let launchAtLogin: LaunchAtLoginManager

    private let libraryProvider: any LibraryProviderProtocol
    private let sportsProvider: any SportsProviderProtocol
    private let autoLoginService: any AutoLoginServicing
    private var autoRefreshTask: Task<Void, Never>?
    private var stalenessWatchdogTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?
    private var sessionKeepAliveTask: Task<Void, Never>?
    private var wakeObserver: (any NSObjectProtocol)?

    private var lastLibraryAutoLoginAt: Date?
    private var lastSportsAutoLoginAt: Date?
    private let autoLoginCooldown: TimeInterval = 60

    public static let defaultStaleAge: TimeInterval = 15 * 60

    public var isLibraryLive: Bool { !libraryProvider.sourceKind.isMock }
    public var isSportsLive: Bool { !sportsProvider.sourceKind.isMock }

    public var shouldUseOffCampusLibraryProxy: Bool {
        settings.useOffCampusLibraryProxy || networkMonitor.campusStatus == .offCampusOnly
    }

    public init(
        libraryProvider: any LibraryProviderProtocol,
        sportsProvider: any SportsProviderProtocol,
        settings: SettingsStore,
        networkMonitor: NetworkMonitor,
        authManager: AuthenticationManager,
        cacheManager: CacheManager = CacheManager(),
        notificationManager: NotificationManager = NotificationManager(),
        launchAtLogin: LaunchAtLoginManager = LaunchAtLoginManager(),
        paymentService: any SportsPaymentProviding = SportsPaymentService.shared,
        autoLoginService: any AutoLoginServicing = AutoLoginService()
    ) {
        self.libraryProvider = libraryProvider
        self.sportsProvider = sportsProvider
        self.settings = settings
        self.networkMonitor = networkMonitor
        self.authManager = authManager
        self.cacheManager = cacheManager
        self.notificationManager = notificationManager
        self.launchAtLogin = launchAtLogin
        self.paymentService = paymentService
        self.autoLoginService = autoLoginService
        self.selectedLibraryCampus = settings.defaultCampus
        self.selectedSportsCampus = settings.defaultCampus
    }

    public func bootstrap() async {
        networkMonitor.start()
        launchAtLogin.refreshStatus()
        if let liveLib = libraryProvider as? LiveLibraryProvider, authManager.readLibraryToken() != nil {
            let verified = await liveLib.verifySession()
            authManager.markLibraryStatus(verified)
        }
        await refreshAll()
        restartAutoRefreshTimer()
        startStalenessWatchdog()
        startSessionKeepAlive()
        startWakeObserver()
    }

    /// Mac 睡眠期间 Task.sleep 不计时，唤醒后立刻检查会话，而不是再等一个心跳周期。
    private func startWakeObserver() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // 等网络（Wi-Fi / 校园网认证）恢复后再刷新，避免把网络未就绪当成掉线。
                try? await Task.sleep(for: .seconds(8))
                await self?.refreshAll()
            }
        }
    }

    public func handleLibrarySessionCaptured(_ session: CapturedLibrarySession) async {
        authManager.saveLibrarySession(
            token: session.token,
            accountHint: session.displayName,
            accNo: session.accNo
        )
        alignHistoryOwners(reservationOwners())
        if session.usedOffCampusProxy && networkMonitor.campusStatus != .campusIntranetReachable {
            settings.useOffCampusLibraryProxy = true
        }
        await refreshLibrary(allowAutoLogin: false)
        await refreshMyReservations()
    }

    public func handleSportsSessionCaptured(_ identity: SportsUserIdentity) async {
        authManager.saveSportsSession(identity: identity)
        alignHistoryOwners(reservationOwners())
        await refreshSports(allowAutoLogin: false)
        await refreshMyReservations()
    }

    /// Saves user credentials to local macOS Keychain and immediately runs auto-login for both systems.
    public func saveCredentialsAndAutoLogin(
        campusCardNumber: String,
        studentId: String,
        password: String
    ) async {
        let creds = StoredCampusCredentials(
            campusCardNumber: campusCardNumber,
            studentId: studentId,
            password: password
        )
        guard !creds.password.isEmpty, (!creds.campusCardNumber.isEmpty || !creds.studentId.isEmpty) else {
            autoLoginStatusMessage = "请填写账号和密码"
            return
        }

        do {
            try authManager.saveCredentials(creds)
        } catch {
            autoLoginStatusMessage = "保存到钥匙串失败"
            return
        }

        settings.autoLoginEnabled = true
        autoLoginHaltedReason = nil
        lastLibraryAutoLoginAt = Date()
        lastSportsAutoLoginAt = Date()
        isAutoLoggingIn = true
        autoLoginStatusMessage = "正在登录图书馆与体育场馆..."

        async let libOutcome = autoLoginService.autoLoginLibrary(
            credentials: creds,
            useOffCampusProxy: shouldUseOffCampusLibraryProxy
        )
        async let sportsOutcome = autoLoginService.autoLoginSports(credentials: creds)
        let (libResult, sportsResult) = await (libOutcome, sportsOutcome)

        var notes: [String] = []

        switch libResult {
        case .librarySucceeded(let session):
            authManager.saveLibrarySession(token: session.token, accountHint: session.displayName, accNo: session.accNo)
            notes.append("图书馆已登录")
        case .credentialError(let msg):
            autoLoginHaltedReason = msg
            notes.append("图书馆：\(msg)")
        case .captchaRequired(let msg):
            notes.append("图书馆：\(msg)")
        case .secondFactorRequired(let msg):
            notes.append("图书馆：\(msg)")
        case .failed(let msg):
            notes.append(msg)
        case .sportsSucceeded:
            break
        }

        switch sportsResult {
        case .sportsSucceeded(let identity):
            authManager.saveSportsSession(identity: identity)
            notes.append("体育已登录")
        case .credentialError(let msg):
            autoLoginHaltedReason = msg
            notes.append("体育：\(msg)")
        case .captchaRequired(let msg):
            notes.append("体育：\(msg)")
        case .secondFactorRequired(let msg):
            notes.append("体育：\(msg)")
        case .failed(let msg):
            notes.append(msg)
        case .librarySucceeded:
            break
        }

        isAutoLoggingIn = false
        autoLoginStatusMessage = notes.joined(separator: " · ")

        // Refresh data directly without re-triggering a second auto-login loop
        async let l: Void = refreshLibrary(allowAutoLogin: false)
        async let s: Void = refreshSports(allowAutoLogin: false)
        async let m: Void = refreshMyReservations()
        _ = await (l, s, m)
    }

    public func clearSecondFactorFlag() {
        needsSecondFactor = false
    }

    public func clearSavedCredentials() {
        authManager.clearCredentials()
        autoLoginHaltedReason = nil
        autoLoginStatusMessage = "已清除本地保存的密码"
    }

    public func refreshAll() async {
        async let libTask: Void = refreshLibrary()
        async let sportsTask: Void = refreshSports()
        async let myTask: Void = refreshMyReservations()
        _ = await (libTask, sportsTask, myTask)
    }

    public func refreshLibrary(allowAutoLogin: Bool = true) async {
        let query = libraryQuery
        if let fetch = libraryFetch, fetch.query == query { await fetch.task.value; return }
        libraryFetch?.task.cancel()
        isRefreshingLibrary = true
        let task = Task { await loadLibrary(query, allowAutoLogin: allowAutoLogin) }
        libraryFetch = (query, task)
        await task.value
        if libraryFetch?.query == query, !task.isCancelled { libraryFetch = nil; isRefreshingLibrary = false }
    }

    private func loadLibrary(_ query: LibraryQuery, allowAutoLogin: Bool) async {
        guard !Task.isCancelled, libraryQuery == query else { return }
        let same = query == libraryResultQuery
        let previous = same ? libraryState.payload : nil
        let previousDate = same ? libraryState.lastUpdatedAt : nil
        libraryState = .loading(previous: previous, lastUpdatedAt: previousDate)
        let cacheKey = query.cacheKey

        // One retry loop: if a silent re-login succeeds we must re-run the same fetch *inside*
        // this call (recursing would be swallowed by the re-entrancy guard above).
        var allowAuto = allowAutoLogin
        while true {
        do {
            let snapshot = try await libraryProvider.fetchSchedule(
                campus: query.campus,
                date: query.date,
                categoryId: query.category
            )
            guard !Task.isCancelled, libraryQuery == query else { return }
            libraryResultQuery = query
            let now = Date()
            try? cacheManager.save(snapshot, forKey: cacheKey, savedAt: now)

            if libraryProvider.sourceKind.isMock && settings.librarySimulation == .staleData {
                let expiredTime = now.addingTimeInterval(-35 * 60)
                libraryState = .stale(
                    data: snapshot,
                    updatedAt: expiredTime,
                    source: libraryProvider.sourceKind,
                    reason: "数据已过期"
                )
            } else {
                libraryState = .loaded(data: snapshot, updatedAt: now, source: libraryProvider.sourceKind)
            }
        } catch let error as ProviderError {
            guard !Task.isCancelled, libraryQuery == query else { return }
            // 图书馆会话可能以「解析失败 / 服务端异常」的形式掉线，而不只是 300；
            // 只要有 token 在，就再静默重登一次，避免用户看到莫名其妙的空列表。
            let shouldTryRelogin = error.kind == .authExpired || authManager.readLibraryToken() != nil
            if shouldTryRelogin {
                if allowAuto, let overrideMessage = await trySilentLibraryAutoLogin() {
                    guard !Task.isCancelled, libraryQuery == query else { return }
                    if overrideMessage.isEmpty {
                        allowAuto = false
                        continue
                    }
                    authManager.markLibraryStatus(.expired)
                    libraryState = .failed(
                        kind: .authExpired,
                        message: overrideMessage,
                        cached: previous,
                        lastUpdatedAt: previousDate
                    )
                    return
                }
                authManager.markLibraryStatus(authManager.readLibraryToken() != nil ? .expired : .notSignedIn)
            }
            let cached = cacheManager.load(LibraryScheduleSnapshot.self, forKey: cacheKey)
            libraryState = .failed(
                kind: error.kind,
                message: error.userMessage,
                cached: cached?.value ?? previous,
                lastUpdatedAt: cached?.savedAt ?? previousDate
            )
        } catch {
            guard !Task.isCancelled, libraryQuery == query else { return }
            libraryState = .failed(
                kind: .serverError(code: nil),
                message: error.localizedDescription,
                cached: previous,
                lastUpdatedAt: previousDate
            )
        }
        break
        }
    }

    public func refreshSports(allowAutoLogin: Bool = true) async {
        let query = sportsQuery
        if let fetch = sportsFetch, fetch.query == query { await fetch.task.value; return }
        sportsFetch?.task.cancel()
        isRefreshingSports = true
        let task = Task { await loadSports(query, allowAutoLogin: allowAutoLogin) }
        sportsFetch = (query, task)
        await task.value
        if sportsFetch?.query == query, !task.isCancelled { sportsFetch = nil; isRefreshingSports = false }
    }

    private func loadSports(_ query: SportsQuery, allowAutoLogin: Bool) async {
        guard !Task.isCancelled, sportsQuery == query else { return }
        sportsConditionNote = nil
        let same = query == sportsResultQuery
        let previous = same ? sportsState.payload : nil
        let previousDate = same ? sportsState.lastUpdatedAt : nil
        sportsState = .loading(previous: previous, lastUpdatedAt: previousDate)
        let cacheKey = query.cacheKey

        var allowAuto = allowAutoLogin
        while true {
        do {
            let snapshot = try await sportsProvider.fetchSchedule(
                campus: query.campus,
                date: query.date,
                sportType: query.sport == "全部" ? nil : query.sport,
                bookingMode: query.mode,
                selectedTimeRange: query.time
            )
            guard !Task.isCancelled, sportsQuery == query else { return }
            let now = Date()
            applySportsConditions(snapshot, requested: query)
            sportsResultQuery = sportsQuery
            try? cacheManager.save(snapshot, forKey: sportsQuery.cacheKey, savedAt: now)
            // A wildcard such as “first time” can show the matching last result offline.
            // Never associate a fallback day, mode or specifically requested time with a different query.
            if query.cacheKey != sportsQuery.cacheKey, query.date == sportsQuery.date, query.mode == sportsQuery.mode,
               (query.time == nil || query.time == sportsQuery.time), (query.sport == "全部" || query.sport == sportsQuery.sport) {
                try? cacheManager.save(snapshot, forKey: query.cacheKey, savedAt: now)
            }

            if sportsProvider.sourceKind.isMock && settings.sportsSimulation == .staleData {
                let expiredTime = now.addingTimeInterval(-40 * 60)
                sportsState = .stale(
                    data: snapshot,
                    updatedAt: expiredTime,
                    source: sportsProvider.sourceKind,
                    reason: "数据已过期"
                )
            } else {
                sportsState = .loaded(data: snapshot, updatedAt: now, source: sportsProvider.sourceKind)
            }
            await refreshUnpaidOrders()
        } catch let error as ProviderError {
            guard !Task.isCancelled, sportsQuery == query else { return }
            if case .authExpired = error {
                if allowAuto, let overrideMessage = await trySilentSportsAutoLogin() {
                    guard !Task.isCancelled, sportsQuery == query else { return }
                    if overrideMessage.isEmpty {
                        allowAuto = false
                        continue
                    }
                    authManager.markSportsStatus(.expired)
                    sportsState = .failed(
                        kind: .authExpired,
                        message: overrideMessage,
                        cached: previous,
                        lastUpdatedAt: previousDate
                    )
                    return
                }
                authManager.markSportsStatus(authManager.readSportsIdentity() != nil ? .expired : .notSignedIn)
            }
            let cached = cacheManager.load(SportsScheduleSnapshot.self, forKey: cacheKey)
            if let value = cached?.value { applySportsConditions(value, requested: query) }
            sportsState = .failed(
                kind: error.kind,
                message: error.userMessage,
                cached: cached?.value ?? previous,
                lastUpdatedAt: cached?.savedAt ?? previousDate
            )
        } catch {
            guard !Task.isCancelled, sportsQuery == query else { return }
            sportsState = .failed(
                kind: .serverError(code: nil),
                message: error.localizedDescription,
                cached: previous,
                lastUpdatedAt: previousDate
            )
        }
        break
        }
    }

    private func applySportsConditions(_ snapshot: SportsScheduleSnapshot, requested query: SportsQuery) {
        var changes: [String] = []
        if !Calendar.current.isDate(query.date, inSameDayAs: snapshot.date) {
            changes.append("日期为 " + SZUDateFormatting.ymdString(from: snapshot.date))
        }
        if let mode = snapshot.effectiveMode, mode != query.mode { changes.append("场次为" + mode.displayName) }
        if query.sport != "全部", !snapshot.activeSportType.isEmpty, query.sport != snapshot.activeSportType {
            changes.append("项目为" + snapshot.activeSportType)
        }
        if let time = query.time, let actual = snapshot.selectedTimeRange, time != actual {
            changes.append("时段为 " + actual)
        }
        sportsConditionNote = changes.isEmpty ? nil : "已按官网开放安排显示，" + changes.joined(separator: "，")
        if !snapshot.activeSportType.isEmpty { selectedSportType = snapshot.activeSportType }
        selectedSportsTimeRange = snapshot.selectedTimeRange
        selectedSportsDate = snapshot.date
        if let mode = snapshot.effectiveMode { selectedSportsBookingMode = mode }
    }

    private func reservationOwners() -> [ReservationSystemKind: String] {
        var result: [ReservationSystemKind: String] = [:]
        for source in ReservationSystemKind.allCases {
            let mock = source == .library ? libraryProvider.sourceKind.isMock : sportsProvider.sourceKind.isMock
            let identity = source == .library
                ? authManager.readLibraryAccNo().map { "acc-\($0)" } ?? authManager.readLibraryToken()
                : authManager.readSportsIdentity()?.userId
            if let key = identity ?? (mock ? "fixture" : nil) {
                let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
                result[source] = (mock ? "mock-" : "") + digest
            }
        }
        return result
    }

    private func historyCacheKey(_ source: ReservationSystemKind, owner: String) -> String {
        "my-reservations-v2-\(source.storageName)-\(owner)"
    }

    private func alignHistoryOwners(_ owners: [ReservationSystemKind: String]) {
        let changed = Set(ReservationSystemKind.allCases.filter { historyOwners[$0] != owners[$0] })
        for source in changed {
            historyBySource[source] = nil
            if let owner = owners[source], !owner.hasPrefix("mock-") {
                historyBySource[source] = cacheManager.load([MyReservationItem].self, forKey: historyCacheKey(source, owner: owner))
            }
        }
        historyOwners = owners
        if !changed.isEmpty {
            staleReservationSources.formUnion(changed)
            let retained = historyBySource.values.flatMap(\.value)
            myReservationsState = .loading(previous: historyBySource.isEmpty ? nil : MyReservationItem.ordered(retained),
                lastUpdatedAt: historyBySource.values.map(\.savedAt).min())
        }
        alignPaymentOwner(owners[.sports])
    }

    public func refreshMyReservations() async {
        guard !isRefreshingReservations else { needsHistoryRefresh = true; return }
        isRefreshingReservations = true
        defer { isRefreshingReservations = false }
        repeat {
            needsHistoryRefresh = false
            let owners = reservationOwners()
            alignHistoryOwners(owners)
            let previous = historyBySource.values.flatMap(\.value)
            myReservationsState = .loading(previous: historyBySource.isEmpty ? nil : MyReservationItem.ordered(previous),
                                           lastUpdatedAt: historyBySource.values.map(\.savedAt).min())
            var errors: [(ServiceErrorKind, String)] = []
            var successful: Set<ReservationSystemKind> = []
            for source in ReservationSystemKind.allCases {
                do {
                    guard let owner = owners[source] else { throw ProviderError.authExpired("请先登录") }
                    let items: [MyReservationItem]
                    switch source {
                    case .library: items = try await libraryProvider.fetchMyReservations()
                    case .sports: items = try await sportsProvider.fetchMyReservations()
                    }
                    guard reservationOwners()[source] == owner else { needsHistoryRefresh = true; continue }
                    let now = Date()
                    historyBySource[source] = CachedEntry(savedAt: now, value: items)
                    if !owner.hasPrefix("mock-") {
                        try? cacheManager.save(items, forKey: historyCacheKey(source, owner: owner), savedAt: now)
                    }
                    successful.insert(source)
                } catch {
                    let e = error as? ProviderError
                    errors.append((e?.kind ?? .serverError(code: nil), "\(source.rawValue)：\(e?.userMessage ?? error.localizedDescription)"))
                }
            }
            guard !Task.isCancelled else { return }
            guard reservationOwners() == owners else { needsHistoryRefresh = true; continue }
            let combined = MyReservationItem.ordered(historyBySource.values.flatMap(\.value))
            let date = historyBySource.values.map(\.savedAt).min() ?? Date()
            let source: DataSourceKind = combined.contains(where: \.isMockData) ? .mock(label: "示例") : .live
            staleReservationSources = Set(ReservationSystemKind.allCases).subtracting(successful)
            if let first = errors.first {
                let message = errors.map(\.1).joined(separator: " · ")
                if historyBySource.isEmpty { myReservationsState = .failed(kind: first.0, message: message, cached: nil, lastUpdatedAt: nil) }
                else { myReservationsState = .stale(data: combined, updatedAt: date, source: source, reason: message) }
            } else {
                myReservationsState = .loaded(data: combined, updatedAt: date, source: source)
            }
            await notificationManager.syncReminders(for: combined, owners: owners,
                authoritative: successful.union(ReservationSystemKind.allCases.filter { owners[$0] == nil }),
                enabled: settings.remindersEnabled)
        } while needsHistoryRefresh
    }

    func reminderEnabled(for item: MyReservationItem) -> Bool {
        guard let owner = historyOwners[item.system], settings.remindersEnabled else { return false }
        return !notificationManager.isMuted(item, owner: owner)
    }

    func setItemReminder(_ enabled: Bool, for item: MyReservationItem) async {
        guard let owner = historyOwners[item.system], reservationOwners()[item.system] == owner else { return }
        notificationManager.setMuted(!enabled, for: item, owner: owner)
        await notificationManager.syncReminders(for: historyBySource[item.system]?.value ?? [], owners: historyOwners,
            authoritative: [item.system], enabled: settings.remindersEnabled)
    }

    func setRemindersEnabled(_ enabled: Bool) async {
        settings.remindersEnabled = enabled
        let owners = reservationOwners()
        alignHistoryOwners(owners)
        await notificationManager.syncReminders(for: historyBySource.values.flatMap(\.value), owners: owners,
            authoritative: Set(historyBySource.keys), enabled: enabled)
    }

    public func submitLibraryBooking(_ request: LibraryBookingRequest) async throws -> BookingSubmitResult {
        guard libraryCanSubmit, let snapshot = libraryState.payload,
              Calendar.current.isDate(request.date, inSameDayAs: snapshot.date),
              let cabin = snapshot.cabins.first(where: { Int($0.id) == request.devId }),
              (cabin.minimumParticipants ?? 1) <= 1,
              let a = LibrarySlotBuilder.parseHHMM(request.startTime), let b = LibrarySlotBuilder.parseHHMM(request.endTime),
              b - a >= cabin.minResvMinutes, b - a <= cabin.maxResvMinutes,
              cabin.slots.contains(where: { $0.status == .available &&
                  (LibrarySlotBuilder.parseHHMM($0.startTime) ?? 1441) <= a &&
                  (LibrarySlotBuilder.parseHHMM($0.endTime) ?? -1) >= b }) else {
            throw ProviderError.parseError("可约时段已变化，请刷新后重新选择")
        }
        isSubmittingLibrary = true
        defer { isSubmittingLibrary = false }
        let result = try await libraryProvider.submitReservation(request)
        showToast(BookingToast(kind: .success, title: result.message, detail: "\(SZUDateFormatting.ymdString(from: request.date))  \(request.startTime)–\(request.endTime)"))
        await refreshLibrary(allowAutoLogin: false)
        await refreshMyReservations()
        return result
    }

    public func submitSportsBooking(slot: SportsVenueSlot) async throws -> BookingSubmitResult {
        guard sportsCanSubmit, slot.canDirectBook, sportsState.payload?.slots.contains(slot) == true,
              selectedVenueName == "全部" || selectedVenueName == slot.venueName else {
            throw ProviderError.parseError("场地状态已变化，请刷新后重新选择")
        }
        isSubmittingSports = true
        defer { isSubmittingSports = false }
        let result = try await sportsProvider.submitReservation(slot: slot)
        showToast(BookingToast(kind: .success, title: result.message,
                               detail: result.requiresPayment ? "请在「我的预约」查看待支付订单" : nil))
        await refreshSports(allowAutoLogin: false)
        await refreshMyReservations()
        if result.requiresPayment { schedulePaymentIfIdentified(orderID: result.sportsOrderWID) }
        return result
    }

    public func evaluateStaleness(now: Date = Date(), maxAge: TimeInterval = ReservationManager.defaultStaleAge) {
        if case .loaded(let data, let updatedAt, let source) = libraryState,
           now.timeIntervalSince(updatedAt) > maxAge {
            libraryState = .stale(data: data, updatedAt: updatedAt, source: source, reason: "数据已过期")
        }
        if case .loaded(let data, let updatedAt, let source) = sportsState,
           now.timeIntervalSince(updatedAt) > maxAge {
            sportsState = .stale(data: data, updatedAt: updatedAt, source: source, reason: "数据已过期")
        }
    }

    public func portalTarget(for cabin: LibraryCabin, slot: LibraryTimeSlot, date: Date) -> ReservationPortalTarget {
        let targetURL = cabin.officialReservationURL(useOffCampusProxy: shouldUseOffCampusLibraryProxy)
        let dateText = SZUDateFormatting.ymdString(from: date)
        return ReservationPortalTarget(
            systemTitle: "图书馆预约",
            url: targetURL,
            fallbackOfficialURL: LibraryCabin.officialEntryURL,
            selectionSummary: "\(cabin.name) · \(dateText) \(slot.rangeText)",
            isMockTarget: libraryState.isMockData
        )
    }

    public func portalTarget(for slot: SportsVenueSlot) -> ReservationPortalTarget {
        ReservationPortalTarget(
            systemTitle: "体育场馆预约",
            url: SportsVenueSlot.officialEntryURL,
            fallbackOfficialURL: SportsVenueSlot.officialEntryURL,
            selectionSummary: "\(slot.sportType) · \(slot.venueName) \(slot.courtNumber) · \(slot.dateText) \(slot.timeRange)",
            isMockTarget: sportsState.isMockData
        )
    }

    public func restartAutoRefreshTimer() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil

        let minutes = settings.autoRefreshMinutes
        guard minutes >= 5 else { return }

        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(minutes * 60))
                guard !Task.isCancelled, let self else { break }
                await self.refreshAll()
            }
        }
    }

    private func startStalenessWatchdog() {
        stalenessWatchdogTask?.cancel()
        stalenessWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { break }
                self.evaluateStaleness()
            }
        }
    }

    // MARK: - Safe Silent Auto-Relogin Helpers

    /// Returns `nil` if auto-login was skipped, `""` if succeeded, or a non-empty message if halted/captcha.
    private func trySilentLibraryAutoLogin() async -> String? {
        guard settings.autoLoginEnabled,
              autoLoginHaltedReason == nil,
              let creds = authManager.readCredentials() else {
            return nil
        }
        if let last = lastLibraryAutoLoginAt, Date().timeIntervalSince(last) < autoLoginCooldown {
            return nil
        }
        lastLibraryAutoLoginAt = Date()
        isAutoLoggingIn = true
        defer { isAutoLoggingIn = false }

        let result = await autoLoginService.autoLoginLibrary(
            credentials: creds,
            useOffCampusProxy: shouldUseOffCampusLibraryProxy
        )
        switch result {
        case .librarySucceeded(let session):
            authManager.saveLibrarySession(token: session.token, accountHint: session.displayName, accNo: session.accNo)
            autoLoginStatusMessage = "图书馆已自动重登"
            return ""
        case .credentialError(let msg):
            autoLoginHaltedReason = msg
            autoLoginStatusMessage = "自动登录已停止：\(msg)"
            return msg
        case .captchaRequired(let msg):
            autoLoginStatusMessage = msg
            return msg
        case .secondFactorRequired(let msg):
            autoLoginStatusMessage = msg
            needsSecondFactor = true
            return msg
        case .failed(let msg):
            return msg
        case .sportsSucceeded:
            return nil
        }
    }

    private func trySilentSportsAutoLogin() async -> String? {
        guard settings.autoLoginEnabled,
              autoLoginHaltedReason == nil,
              let creds = authManager.readCredentials() else {
            return nil
        }
        if let last = lastSportsAutoLoginAt, Date().timeIntervalSince(last) < autoLoginCooldown {
            return nil
        }
        lastSportsAutoLoginAt = Date()
        isAutoLoggingIn = true
        defer { isAutoLoggingIn = false }

        let result = await autoLoginService.autoLoginSports(credentials: creds)
        switch result {
        case .sportsSucceeded(let identity):
            authManager.saveSportsSession(identity: identity)
            autoLoginStatusMessage = "体育场馆已自动重登"
            return ""
        case .credentialError(let msg):
            autoLoginHaltedReason = msg
            autoLoginStatusMessage = "自动登录已停止：\(msg)"
            return msg
        case .captchaRequired(let msg):
            autoLoginStatusMessage = msg
            return msg
        case .secondFactorRequired(let msg):
            autoLoginStatusMessage = msg
            needsSecondFactor = true
            return msg
        case .failed(let msg):
            return msg
        case .librarySucceeded:
            return nil
        }
    }

    // MARK: - 一键预约（One-tap booking）

    func presentBookingError(_ error: Error) {
        let detail = (error as? ProviderError)?.userMessage ?? error.localizedDescription
        showToast(BookingToast(kind: .failure, title: "预约未完成", detail: detail))
    }

    /// 计算图书馆一键预约的默认起止时间（起点为时段开始，时长取设置值并夹紧到规则内）。
    public func defaultWindow(for slot: LibraryTimeSlot, cabin: LibraryCabin) -> (start: String, end: String) {
        guard let startMin = LibrarySlotBuilder.parseHHMM(slot.startTime),
              let slotEndMin = LibrarySlotBuilder.parseHHMM(slot.endTime),
              slotEndMin > startMin else {
            return (slot.startTime, slot.endTime)
        }
        let minDuration = max(15, cabin.minResvMinutes)
        let maxDuration = max(minDuration, cabin.maxResvMinutes)
        let slotLength = slotEndMin - startMin
        let requested = max(minDuration, settings.defaultBookingMinutes)
        let usable = min(requested, maxDuration, slotLength)
        var endMin = startMin + max(minDuration, usable)
        if endMin > slotEndMin { endMin = slotEndMin }
        return (slot.startTime, LibrarySlotBuilder.formatHHMM(endMin))
    }

    // MARK: - 体育支付

    private func alignPaymentOwner(_ owner: String?) {
        guard paymentOwner != owner else { return }
        paymentOwner = owner
        unpaidRevision += 1
        unpaidSportsOrders = []
        autoPaymentOrderID = nil
        requestPaymentSelection = false
        paymentStatusMessage = nil
    }

    public func refreshUnpaidOrders() async {
        let owner = reservationOwners()[.sports]
        alignPaymentOwner(owner)
        guard owner != nil, !sportsProvider.sourceKind.isMock else { return }
        unpaidRevision += 1
        let ticket = unpaidRevision
        do {
            let orders = try await paymentService.unpaidOrders()
            guard ticket == unpaidRevision, owner == reservationOwners()[.sports] else { return }
            unpaidSportsOrders = orders
        } catch {
            guard ticket == unpaidRevision, owner == reservationOwners()[.sports] else { return }
            paymentStatusMessage = "待支付列表暂未更新，请稍后刷新。"
        }
    }

    public func schedulePaymentIfIdentified(orderID: String?) {
        autoPaymentOrderID = nil
        requestPaymentSelection = false
        guard settings.autoOpenPaymentAfterBooking else { return }
        guard let orderID, !orderID.isEmpty else {
            requestPaymentSelection = true
            paymentStatusMessage = "请选择刚预约的订单。"
            return
        }
        paymentStatusMessage = nil
        autoPaymentOrderID = orderID
    }

    public func consumePaymentSelection() -> Bool {
        defer { requestPaymentSelection = false }
        return requestPaymentSelection
    }

    public func consumeAutoPaymentOrderID() -> String? {
        defer { autoPaymentOrderID = nil }
        return settings.autoOpenPaymentAfterBooking ? autoPaymentOrderID : nil
    }

    public func preparePayment(orderID: String) async throws -> SportsPaymentContext {
        if AppRuntime.isIsolated && paymentService is SportsPaymentService { throw SportsPaymentError.noUnpaidOrder }
        let owner = reservationOwners()[.sports]
        alignPaymentOwner(owner)
        guard let owner, !orderID.isEmpty else { throw SportsPaymentError.noUnpaidOrder }
        // A stale row, an expired order or a reordered list can never select another WID.
        let fresh = try await paymentService.unpaidOrders()
        guard owner == reservationOwners()[.sports] else { throw SportsPaymentError.authExpired }
        unpaidSportsOrders = fresh
        guard let order = fresh.first(where: { $0.id == orderID }) else { throw SportsPaymentError.noUnpaidOrder }
        let quote = try await paymentService.quote(for: order)
        guard owner == reservationOwners()[.sports] else { throw SportsPaymentError.authExpired }
        guard let channel = quote.recommendedChannel else { throw SportsPaymentError.missingChannel }
        let password = authManager.paymentPassword ?? ""
        let credentials = authManager.readCredentials()
        let identity = authManager.readSportsIdentity()?.userId ?? ""
        let savedIDs = [credentials?.campusCardNumber, credentials?.studentId].compactMap { $0 }.filter { !$0.isEmpty }
        let account = savedIDs.contains(identity) ? savedIDs.first ?? identity : identity
        return SportsPaymentContext(order: order, quote: quote, channel: channel,
            account: account, password: password, owner: owner)
    }

    public func finishPaymentFlow(orderID: String, owner: String, state: SportsPaymentState) async {
        let current = reservationOwners()[.sports]
        alignPaymentOwner(current)
        guard owner == current else { return }
        let verified: SportsPaymentState
        if state == .paid || state == .cancelled { verified = state }
        else { verified = await paymentService.paymentState(orderID: orderID) }
        guard owner == reservationOwners()[.sports] else { return }
        paymentStatusMessage = verified.label
        showToast(BookingToast(kind: verified == .paid ? .success : .info, title: verified.label,
                               detail: verified == .unknown ? "请在「我的预约」或学校官网核对后再支付。" : nil))
        await refreshUnpaidOrders()
        await refreshMyReservations()
    }

    public func notePaymentError(_ error: Error) {
        autoPaymentOrderID = nil
        let message: String
        if let paymentError = error as? SportsPaymentError {
            message = paymentError.userMessage
        } else {
            message = error.localizedDescription
        }
        paymentStatusMessage = message
        showToast(BookingToast(kind: .failure, title: "无法打开此订单的支付页", detail: message, followUpURL: SportsVenueSlot.myBookingURL))
    }

    /// 图书馆 IC 的会话有闲置超时；每 8 分钟轻量心跳一次，能显著减少「用着用着就掉登录」。
    public func startSessionKeepAlive() {
        sessionKeepAliveTask?.cancel()
        sessionKeepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8 * 60))
                guard !Task.isCancelled, let self else { return }
                guard self.authManager.readLibraryToken() != nil else {
                    // 没有 token 但已保存密码：交给 refreshLibrary 走静默重登，而不是永远跳过。
                    if self.settings.autoLoginEnabled,
                       self.autoLoginHaltedReason == nil,
                       self.authManager.readCredentials() != nil {
                        await self.refreshLibrary()
                    }
                    continue
                }
                guard let live = self.libraryProvider as? LiveLibraryProvider else { continue }
                var status = await live.verifySession()
                if !status.isSignedIn {
                    // 合盖、切 Wi-Fi 或校园网认证期间的一次超时不应当被当成掉线：隔几秒复查一次。
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { return }
                    status = await live.verifySession()
                }
                if !status.isSignedIn {
                    self.authManager.markLibraryStatus(status)
                    await self.refreshLibrary()
                }
            }
        }
    }

    // MARK: - Toast

    public func dismissToast() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        bookingToast = nil
    }

    private func showToast(_ toast: BookingToast) {
        toastDismissTask?.cancel()
        bookingToast = toast
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(toast.kind == .success ? 6 : 9))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.bookingToast = nil }
        }
    }

}
