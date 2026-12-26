import AppKit
import Darwin
import Foundation
import Observation

/// The engine replaces its JSON file atomically. A stat is enough to skip decoding unchanged bytes.
struct CampusHeartbeatReader {
    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            (device, inode, size) = (info.st_dev, info.st_ino, info.st_size)
            (seconds, nanoseconds) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }
    }
    private var stamp: FileStamp?
    private var pid: Int32?

    mutating func poll(_ file: URL, residentPID: Int32, previous: CampusNetworkSnapshot, now: Date,
                       read: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> CampusNetworkSnapshot {
        var candidate = previous
        if pid != residentPID {
            pid = residentPID
            stamp = nil
            if previous.pid != residentPID { candidate = CampusNetworkSnapshot() }
        }
        if let current = FileStamp(file) {
            if current != stamp, let data = try? read(file) {
                stamp = current
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let decoded = CampusNetworkSnapshot(json: json)
                    if decoded.pid == residentPID, decoded.updatedAt != nil { candidate = decoded }
                }
            }
        } else {
            stamp = nil
        }
        // No rewrite, an unreadable heartbeat or an obsolete PID never extends the last verified time.
        return candidate.displaySnapshot(at: now)
    }
}

/// 校园网认证内核（AutoSZUWeb）的宿主侧控制器。
///
/// 内核以内嵌模式（`AUTOSZUWEB_EMBEDDED=1`）常驻运行：不创建自己的菜单栏图标、
/// 不注册登录自启、不注册全局命令，只保留门户识别与自动认证循环，并把实时状态写进
/// `~/Library/Application Support/AutoSZUWeb/runtime-status.json`。本控制器负责：
///
/// - 首次运行把随包的认证内核安装到 App Support 的独立目录；
/// - 每 2 秒检查文件元数据与进程，只在状态变化时读取正文，内核异常退出时自动重启；
/// - 通过内核自带的 `--cli` 接口执行认证、诊断、改账号密码、看事件；
/// - 退出时回收自己拉起的那个内核进程。
///
/// 数据目录沿用 AutoSZUWeb 的既有目录，凭据、日志、门户指纹都不需要迁移。
@MainActor
@Observable
public final class CampusNetworkController {
    public static let shared = CampusNetworkController()

    // MARK: - 对 UI 暴露的状态

    public private(set) var snapshot = CampusNetworkSnapshot()
    // A system-path result is display-only. Keep the engine heartbeat intact
    // for authentication decisions, diagnostics and wake measurements.
    private var systemOnline = false
    @ObservationIgnored private var systemCheck: Task<Void, Never>?

    var displaySnapshot: CampusNetworkSnapshot {
        snapshot.forDisplay(systemOnline: systemOnline)
    }

    private func resetSystemCheck() {
        systemCheck?.cancel()
        systemCheck = nil
        systemOnline = false
    }

    private func updateSystemCheck(_ next: CampusNetworkSnapshot) {
        if !next.needsSystemCheck || next.ip != snapshot.ip || next.pid != snapshot.pid ||
            next.networkLabel != snapshot.networkLabel || next.state != snapshot.state {
            resetSystemCheck()
        }
        guard next.needsSystemCheck, systemCheck == nil else { return }
        systemCheck = Task { [weak self] in
            while !Task.isCancelled {
                let reachable = await SystemInternetCheck.run()
                guard !Task.isCancelled, self != nil else { return }
                self?.systemOnline = reachable
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    public private(set) var isEngineRunning = false
    public private(set) var engineVersion = ""
    public var displayEngineVersion: String {
        let bundled = Bundle.main.object(forInfoDictionaryKey: "SZUEngineVersion") as? String
        return CampusSupportReport.safeVersion(engineVersion.isEmpty ? bundled : engineVersion)
    }
    private(set) var wakeHistory: CampusWakeHistory
    @ObservationIgnored private var wakeMeasurement: CampusWakeMeasurement?
    @ObservationIgnored private var beforeSleep: CampusNetworkSnapshot?
    @ObservationIgnored private var powerObservers: [NSObjectProtocol] = []
    private var reportDiagnostic: String?
    public private(set) var accountHint = ""
    public private(set) var credentialsSaved = false
    private(set) var configRevision: UInt64 = 0
    public private(set) var lastError: String?
    private(set) var lastManualCheck: CampusManualCheck?
    public private(set) var isAuthenticating = false
    public private(set) var isDiagnosing = false
    public private(set) var diagnosticLines: [String] = []
    public private(set) var events: [CampusNetworkEvent] = []
    public private(set) var isSavingCredentials = false

    public struct CampusNetworkEvent: Identifiable, Sendable, Equatable {
        public let id: String
        public let time: String
        public let title: String
        public let detail: String
        public let kind: String
    }

    // MARK: - 内部状态

    private var resident: Process?
    @ObservationIgnored private var heartbeatReader = CampusHeartbeatReader()
    private var pollTask: Task<Void, Never>?
    private var lastLaunchAttempt = Date.distantPast
    private var wantsEngine = false
    private var didLoadConfig = false
    private(set) var ownership: CampusNetworkOwnership = .unconfigured
    private var inspecting = false
    private var activationAllowed = false
    private let optInKey = "campus-network.managed-by-assistant.v1"

    var statusTitle: String {
        switch ownership {
        case .unconfigured: return "尚未配置校园网"
        case .offerExisting: return "已有校园网配置"
        case .conflict: return "其他校园网服务在用"
        case .managed:
            guard isEngineRunning else { return "内核未运行" }
            // A reachable campus portal can coexist with an unauthenticated session.
            // The state key "online" describes internet access.
            return displaySnapshot.connectionTitle
        }
    }


    private let isFixture: Bool
    private init(isFixture: Bool = false) {
        self.isFixture = isFixture
        wakeHistory = CampusWakeHistory(defaults: isFixture || AppRuntime.isIsolated ? nil : .standard)
    }

    func clearWakeHistory() {
        wakeHistory.clear()
    }

    func supportReport() -> String {
        CampusSupportReport.preview(engineVersion: displayEngineVersion, snapshot: snapshot.displaySnapshot(at: Date()),
                                    history: wakeHistory, diagnostic: reportDiagnostic)
    }

    /// Isolated status for the Debug workspace and tests; it never spawns or reads a helper.
    static func isolated() -> CampusNetworkController {
        let model = CampusNetworkController(isFixture: true)
        model.snapshot.state = .online
        model.snapshot.networkLabel = "深大教学区 SRun"
        model.snapshot.updatedAt = Date()
        model.snapshot.latencyMs = 26
        model.ownership = .managed
        model.isEngineRunning = true
        model.credentialsSaved = false
        #if DEBUG
        if ProcessInfo.processInfo.environment["SZU_PANEL_PREVIEW_DETAIL"] == "1" {
            model.credentialsSaved = true
            model.accountHint = "已配置 · 尾号 3456（示例）"
            model.snapshot.lastAuthTime = "21:39"
            model.snapshot.lastAuthMethod = "ePortal(宿舍区)"
            model.snapshot.retryBlocked = true
            model.snapshot.retryText = "宿舍自动登录已暂停，请核对校园卡号和统一身份认证密码。"
        }
        #endif
        return model
    }

    /// An explicit refresh reads published status and summaries only.
    public func refreshStatus() {
        guard !isFixture, !AppRuntime.isIsolated else { return }
        if ownership == .managed, resident?.isRunning == true {
            refreshFromDisk()
            loadConfigSummary()
            loadEvents()
        } else {
            Task { await inspectStartup() }
        }
    }


    // MARK: - 路径

    private var fileManager: FileManager { .default }

    private var supportDirectory: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("SZUReservationAssistant", isDirectory: true)
    }

    /// 认证内核安装目录，内部保持 `Contents/MacOS` + `Contents/Frameworks` 布局，
    /// 因为内核用 `@executable_path/../Frameworks` 引用随包的 libcurl / OpenSSL。
    private var engineRoot: URL { supportDirectory.appendingPathComponent("CampusNetwork", isDirectory: true) }
    private var engineBinary: URL { engineRoot.appendingPathComponent("Contents/MacOS/AutoSZUWeb") }
    private var engineMarker: URL { engineRoot.appendingPathComponent(".installed-revision") }
    private var engineLog: URL { supportDirectory.appendingPathComponent("campus-network.log") }

    /// 内核自己的数据目录（账号密文、日志、门户指纹都在这里，不自造新目录）。
    private var engineDataDirectory: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("AutoSZUWeb", isDirectory: true)
    }

    private var statusFile: URL { engineDataDirectory.appendingPathComponent("runtime-status.json") }

    // MARK: - 生命周期

    public func start() {
        guard !isFixture, !AppRuntime.isIsolated, !activationAllowed else { return }
        activationAllowed = true
        let center = NSWorkspace.shared.notificationCenter
        powerObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.resetSystemCheck()
                    self?.beforeSleep = self?.snapshot
                    self?.wakeMeasurement = nil
                }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    defer { self.beforeSleep = nil }
                    guard self.ownership == .managed, self.isEngineRunning else { return }
                    self.wakeMeasurement = CampusWakeMeasurement(at: Date(), previous: self.beforeSleep ?? self.snapshot)
                }
            }
        ]
        Task { await inspectStartup() }
    }

    private func detectOwnership(optIn: Bool?) async -> CampusNetworkOwnership {
        let plist = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(CampusNetworkMigration.legacyID).plist")
        let registered = fileManager.fileExists(atPath: plist.path)
        let loaded = registered ? true : await CampusNetworkMigration.hasLoadedJob()
        return CampusNetworkMigration.decision(legacyAppRunning: CampusNetworkMigration.oldUIRunning(), legacyJob: loaded,
            lock: resident?.isRunning == true ? .free : CampusNetworkMigration.lockStatus(at: engineDataDirectory.appendingPathComponent("AutoSZUWeb.instance.lock")),
            hasConfiguration: fileManager.fileExists(atPath: engineDataDirectory.appendingPathComponent("setting.json").path),
            previouslyEmbedded: fileManager.fileExists(atPath: engineMarker.path), optedIn: optIn)
    }

    /// Only an explicit handoff (or a previously configured embedded install) may run the resident.
    func inspectStartup(acceptExisting: Bool = false) async {
        guard !isFixture, !AppRuntime.isIsolated, activationAllowed, !inspecting else { return }
        inspecting = true
        defer { inspecting = false }
        let saved = UserDefaults.standard.object(forKey: optInKey) as? Bool
        let mode = await detectOwnership(optIn: acceptExisting ? true : saved)
        guard activationAllowed else { return }
        ownership = mode
        guard mode == .managed else {
            wantsEngine = false
            isEngineRunning = false
            snapshot = CampusNetworkSnapshot()
            // An old autostart/instance must not silently hand off when it later disappears.
            if case .conflict = mode { UserDefaults.standard.set(false, forKey: optInKey) }
            return
        }
        ensureEngineInstalled()
        guard lastError == nil else { return }
        didLoadConfig = false
        await fetchConfigSummary()
        guard activationAllowed else { return }
        guard didLoadConfig, credentialsSaved else {
            wantsEngine = false
            ownership = .unconfigured
            if !didLoadConfig { lastError = "未能读取校园网配置，原文件已保留。" }
            return
        }
        if acceptExisting { UserDefaults.standard.set(true, forKey: optInKey) }
        wantsEngine = true
        launchEngineIfNeeded()
        if pollTask == nil {
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    self.refreshFromDisk()
                    if self.wantsEngine, self.resident?.isRunning != true,
                       Date().timeIntervalSince(self.lastLaunchAttempt) > 8 {
                        // Recheck after a crash/update. Never restart against a new foreign owner.
                        await self.inspectStartup()
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
        loadEvents()
    }

    /// App 退出时调用：回收由本控制器拉起的认证内核。
    public func shutdown() {
        activationAllowed = false
        for observer in powerObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        powerObservers.removeAll()
        wakeMeasurement = nil
        beforeSleep = nil
        wantsEngine = false
        resetSystemCheck()
        pollTask?.cancel()
        pollTask = nil
        if let process = resident, process.isRunning {
            process.terminate()
        }
        resident = nil
    }

    // MARK: - 内核安装

    private var bundledEngineBinary: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Helpers/AutoSZUWeb.bin")
    }

    private var bundledFrameworks: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Helpers/Frameworks", isDirectory: true)
    }

    private func ensureEngineInstalled() {
        guard let binary = bundledEngineBinary, let frameworks = bundledFrameworks else {
            lastError = "安装包里没有校园网组件，已有设置未改动。"
            return
        }
        do {
            try EmbeddedEngineInstaller.install(binary: binary, frameworks: frameworks, into: engineRoot)
            lastError = nil
        } catch { lastError = "校园网组件安装失败（\(error.localizedDescription)）。请重新下载安装包。" }
    }

    // MARK: - 拉起与状态轮询

    private func launchEngineIfNeeded() {
        guard wantsEngine else { return }
        if let process = resident, process.isRunning {
            isEngineRunning = true
            return
        }
        // 内核重启节流，避免崩溃循环时刷屏。
        guard Date().timeIntervalSince(lastLaunchAttempt) > 8 else { return }
        guard fileManager.isExecutableFile(atPath: engineBinary.path) else {
            isEngineRunning = false
            return
        }
        lastLaunchAttempt = Date()

        let process = Process()
        process.executableURL = engineBinary
        var environment = ProcessInfo.processInfo.environment
        environment["AUTOSZUWEB_EMBEDDED"] = "1"
        process.environment = environment

        if let handle = logHandle() {
            process.standardOutput = handle
            process.standardError = handle
        }

        do {
            try process.run()
            heartbeatReader = CampusHeartbeatReader()
            if snapshot != CampusNetworkSnapshot() { snapshot = CampusNetworkSnapshot() }
            if !engineVersion.isEmpty { engineVersion = "" }
            resident = process
            isEngineRunning = true
            lastError = nil
        } catch {
            isEngineRunning = false
            lastError = "无法启动校园网认证内核：\(error.localizedDescription)"
        }
    }

    private func logHandle() -> FileHandle? {
        try? fileManager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: engineLog.path) {
            fileManager.createFile(atPath: engineLog.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: engineLog) else { return nil }
        handle.seekToEndOfFile()
        return handle
    }

    private func refreshFromDisk() {
        guard !isFixture, !AppRuntime.isIsolated else { return }
        guard let resident, resident.isRunning else {
            wakeMeasurement = nil
            resetSystemCheck()
            if isEngineRunning { isEngineRunning = false }
            if snapshot != CampusNetworkSnapshot() { snapshot = CampusNetworkSnapshot() }
            if !engineVersion.isEmpty { engineVersion = "" }
            return
        }
        if !isEngineRunning { isEngineRunning = true }
        let next = heartbeatReader.poll(statusFile, residentPID: resident.processIdentifier, previous: snapshot, now: Date())
        if let result = wakeMeasurement?.observe(next, now: Date()), result != .pending {
            if case let .finished(sample) = result { wakeHistory.append(sample) }
            wakeMeasurement = nil
        }
        updateSystemCheck(next)
        if next != snapshot { snapshot = next }
        if lastManualCheck?.isSuperseded(by: next, at: Date()) == true { lastManualCheck = nil }
        if next.version != engineVersion { engineVersion = next.version }
    }

    // MARK: - 配置摘要

    public func loadConfigSummary() {
        guard !isFixture, !AppRuntime.isIsolated else { return }
        Task { await self.fetchConfigSummary() }
    }

    private func fetchConfigSummary() async {
        guard fileManager.isExecutableFile(atPath: engineBinary.path) else { return }
        let result = await runEngine(["--cli", "config", "show", "--json"], timeout: 15)
        guard let payload = Self.jsonObject(from: result.output),
              let data = payload["data"] as? [String: Any] else { return }
        didLoadConfig = true
        accountHint = data["account_hint"] as? String ?? ""
        credentialsSaved = data["credentials_saved"] as? Bool ?? false
        configRevision &+= 1
        if let autoAuth = data["auto_auth"] as? Bool {
            snapshot.autoAuth = autoAuth
        }
    }

    // MARK: - 认证 / 诊断 / 设置

    public func authenticateNow() async {
        guard ownership == .managed, isEngineRunning, credentialsSaved, !isAuthenticating, !isSavingCredentials else { return }
        isAuthenticating = true
        lastManualCheck = nil
        defer { isAuthenticating = false }

        let result = await runEngine(["--cli", "auth", "--saved", "--json"], timeout: 120)
        lastManualCheck = Self.manualCheck(status: result.status, output: result.output, completedAt: Date())
        refreshFromDisk()
        loadEvents()
    }

    /// CLI 退出 0 只代表门户接受了请求或已有会话。是否能上网由本轮外网复查确定。
    static func manualCheck(status: Int32, output: String, completedAt: Date) -> CampusManualCheck {
        let payload = jsonObject(from: output)
        let error = payload?["error"] as? [String: Any]
        let data = payload?["data"] as? [String: Any]
        let pending = (status == 1 && payload?["ok"] as? Bool == false &&
                       error?["code"] as? String == "connectivity_unverified") ||
                      (status == 0 && payload?["ok"] as? Bool == true && error == nil &&
                       data?["authenticated"] as? Bool == true && data?["internet_verified"] as? Bool == false)
        return CampusManualCheck(completedAt: completedAt,
            message: manualAuthMessage(status: status, output: output, payload: payload), awaitingConnectivity: pending)
    }

    static func manualAuthMessage(status: Int32, output: String) -> String {
        manualAuthMessage(status: status, output: output, payload: jsonObject(from: output))
    }

    private static func manualAuthMessage(status: Int32, output: String, payload: [String: Any]?) -> String {
        if let error = payload?["error"] as? [String: Any],
           let message = error["message"] as? String, !message.isEmpty {
            return message
        }
        switch status {
        case 75: return "已有一轮认证在进行中，请稍候"
        case 3: return "另一个网络操作正在进行，稍后再试"
        case 124: return "认证等待超时，尚未确认外网连通。"
        case 0: break
        default:
            if payload == nil, let message = extractMessage(from: output) { return message }
            return "认证未完成（退出码 \(status)）"
        }
        guard payload?["ok"] as? Bool == true,
              let data = payload?["data"] as? [String: Any],
              data["authenticated"] as? Bool == true else {
            return "本次认证结果无法确认，可运行一键诊断。"
        }
        if data["dormitory_verification_pending"] as? Bool == true {
            return "宿舍网连接尚未确认恢复，可运行一键诊断。"
        }
        if data["internet_verified"] as? Bool == true {
            if data["already_online"] as? Bool == true { return "已有连接可用，本次检查未验证保存的密码。" }
            return "外网复查通过，当前可以上网。"
        }
        let portal = data["already_online"] as? Bool == true ? "门户显示已在线" : "门户已接受认证"
        return portal + "，尚未确认外网连通。可运行一键诊断。"
    }

    public func runDiagnose() async {
        guard ownership == .managed, isEngineRunning, !isDiagnosing else { return }
        isDiagnosing = true
        defer { isDiagnosing = false }

        let result = await runEngine(["--diagnose", "--json"], timeout: 45)
        guard let payload = Self.jsonObject(from: result.output),
              let data = payload["data"] as? [String: Any] else {
            reportDiagnostic = "诊断未返回可解析结果"
            diagnosticLines = ["诊断未返回可解析结果（退出码 \(result.status)）"]
            return
        }
        diagnosticLines = Self.formatDiagnose(data)
        reportDiagnostic = CampusSupportReport.diagnosticSummary(data)
    }

    public func clearDiagnostics() {
        diagnosticLines = []
        reportDiagnostic = nil
    }

    /// Opens no network connection. The helper checks the full card again
    /// before a confirmed update. It never returns a password or digest.
    func compareCampusPassword(with auth: AuthenticationManager,
                               apply: Bool = false) async -> CampusPasswordComparison {
        guard !isFixture, !AppRuntime.isIsolated, activationAllowed, ownership == .managed,
              isEngineRunning, credentialsSaved, !isSavingCredentials, !apply || !inspecting,
              !apply || (!isAuthenticating && !snapshot.authInProgress),
              auth.hasSavedCredentials, let identity = auth.readCredentials(),
              let input = CampusPasswordComparison.input(for: identity) else { return .unavailable }
        let revision = auth.credentialRevision
        ensureEngineInstalled()
        guard lastError == nil else { return .unavailable }
        if apply { isSavingCredentials = true }
        defer { if apply { isSavingCredentials = false } }
        let result = await runEngine(["--cli", "config", apply ? "sync-campus" : "compare-campus", "--json"],
                                     stdinText: input, timeout: 15)
        let comparison = CampusPasswordComparison.parse(status: result.status, output: result.output, applying: apply)
        if comparison == .updated { lastManualCheck = nil }
        guard revision == auth.credentialRevision, auth.hasSavedCredentials, ownership == .managed,
              activationAllowed else { return .unavailable }
        return comparison
    }

    public func saveCredentials(account: String, password: String) async -> String? {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else { return "请填写校园网账号" }
        guard !password.isEmpty else { return "请填写校园网密码" }
        guard password.utf8.count <= 512, password.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else {
            return "密码过长或含有换行等控制字符，请重新输入"
        }
        guard !isAuthenticating, !snapshot.authInProgress else { return "正在认证，请稍后再保存" }
        guard activationAllowed, !isSavingCredentials, !inspecting else { return "请稍候再试" }

        isSavingCredentials = true
        defer { isSavingCredentials = false }
        let detected = await detectOwnership(optIn: true)
        if case .conflict(let message) = detected { ownership = detected; return message }
        ensureEngineInstalled()
        if let lastError { return lastError }
        let result = await runEngine(
            ["--cli", "config", "set-credentials", "--account", trimmedAccount, "--password-stdin", "--json"],
            stdinText: password + "\n",
            timeout: 30
        )
        guard result.status == 0 else {
            return Self.extractMessage(from: result.output) ?? "保存失败（退出码 \(result.status)）"
        }
        UserDefaults.standard.set(true, forKey: optInKey)
        lastManualCheck = nil
        await inspectStartup(acceptExisting: true)
        return nil
    }

    public func setAutoAuth(_ enabled: Bool) async {
        guard ownership == .managed, isEngineRunning else { return }
        let result = await runEngine(["--cli", "config", "auto-auth", enabled ? "on" : "off", "--json"], timeout: 15)
        if result.status == 0 {
            snapshot.autoAuth = enabled
        } else {
            lastError = Self.extractMessage(from: result.output) ?? "切换自动认证失败"
        }
    }

    public func loadEvents() {
        guard !isFixture, !AppRuntime.isIsolated else { return }
        Task {
            let result = await self.runEngine(["--cli", "logs", "events", "--tail", "6", "--json"], timeout: 15)
            guard let payload = Self.jsonObject(from: result.output),
                  let data = payload["data"] as? [String: Any],
                  let raw = data["events"] as? [[String: Any]] else { return }
            self.events = raw.compactMap { item in
                guard let time = item["formatted_time"] as? String,
                      let title = item["title"] as? String else { return nil }
                return CampusNetworkEvent(
                    id: "\(time)-\(title)",
                    time: time,
                    title: title,
                    detail: item["detail"] as? String ?? "",
                    kind: item["kind"] as? String ?? ""
                )
            }
        }
    }

    // MARK: - 执行内核命令

    private struct EngineResult {
        let status: Int32
        let output: String
    }

    private func runEngine(_ arguments: [String], stdinText: String? = nil, timeout: TimeInterval) async -> EngineResult {
        guard !isFixture, !AppRuntime.isIsolated else { return EngineResult(status: 1, output: "演示模式") }
        guard fileManager.isExecutableFile(atPath: engineBinary.path) else {
            return EngineResult(status: 127, output: "认证内核尚未安装")
        }

        let outputURL = fileManager.temporaryDirectory
            .appendingPathComponent("szu-campus-\(UUID().uuidString).out")
        fileManager.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        guard let handle = try? FileHandle(forWritingTo: outputURL) else {
            return EngineResult(status: 127, output: "无法创建临时输出文件")
        }
        defer {
            try? handle.close()
            try? fileManager.removeItem(at: outputURL)
        }

        let process = Process()
        process.executableURL = engineBinary
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["AUTOSZUWEB_EMBEDDED"] = "1"
        process.environment = environment
        process.standardOutput = handle
        process.standardError = handle

        var stdinPipe: Pipe?
        if stdinText != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        }

        do {
            try process.run()
        } catch {
            return EngineResult(status: 127, output: "无法执行认证内核：\(error.localizedDescription)")
        }

        if let text = stdinText, let pipe = stdinPipe, let data = text.data(using: .utf8) {
            pipe.fileHandleForWriting.write(data)
        }
        try? stdinPipe?.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(120))
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let killDeadline = Date().addingTimeInterval(3)
            while process.isRunning && Date() < killDeadline {
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
        try? handle.synchronize()
        let output = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
        if timedOut {
            return EngineResult(status: 124, output: output.isEmpty ? "命令超时（\(Int(timeout)) 秒）" : output)
        }
        return EngineResult(status: process.terminationStatus, output: output)
    }

    // MARK: - 解析帮助

    private static func jsonObject(from output: String) -> [String: Any]? {
        guard let start = output.firstIndex(of: "{") else { return nil }
        let text = String(output[start...])
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func extractMessage(from output: String) -> String? {
        if let payload = jsonObject(from: output),
           let error = payload["error"] as? [String: Any],
           let message = error["message"] as? String {
            return message
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.split(separator: "\n").suffix(1).first.map(String.init) ?? trimmed
    }

    private static func formatDiagnose(_ data: [String: Any]) -> [String] {
        var lines: [String] = []
        if let verdict = data["verdict"] as? String, !verdict.isEmpty {
            lines.append(verdict)
        }
        if let physical = data["physical"] as? [String: Any] {
            let interface = physical["interface"] as? String ?? "—"
            let ip = physical["ip_masked"] as? String ?? "—"
            lines.append("物理网络：\(interface) · \(ip)")
        }
        if let dns = data["dns"] as? [String: Any] {
            let ok = dns["ok"] as? Bool ?? false
            let host = dns["host"] as? String ?? "—"
            lines.append("DNS：\(ok ? "正常" : "异常") · \(host)")
        }
        if let campus = data["campus"] as? [String: Any] {
            let portal = campus["portal_name"] as? String ?? "未识别门户"
            let session = campus["session"] as? String ?? "未知"
            lines.append("校园门户：\(portal) · 会话 \(session)")
        }
        if let internet = data["internet"] as? [String: Any] {
            if let route = internet["default_route"] as? [String: Any],
               let summary = route["summary"] as? String {
                lines.append("默认路由：\(summary)")
            }
            if let direct = internet["physical_direct"] as? [String: Any],
               let summary = direct["summary"] as? String {
                lines.append("物理直连：\(summary)")
            }
        }
        if let route = data["default_route"] as? [String: Any],
           let tunnel = route["tunnel_default"] as? Bool {
            lines.append("代理接管默认路由：\(tunnel ? "是" : "否")")
        }
        return lines
    }
}

private final class SystemInternetCheck: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func run() async -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 9
        let session = URLSession(configuration: config, delegate: SystemInternetCheck(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await withTaskGroup(of: Bool.self) { group in
            for host in ["wifi.vivo.com.cn", "connectivitycheck.platform.hicloud.com"] {
                group.addTask {
                    guard let url = URL(string: "https://" + host + "/generate_204"),
                          let (_, response) = try? await session.data(from: url),
                          let http = response as? HTTPURLResponse else { return false }
                    return http.statusCode == 204 && http.url == url
                }
            }
            for await success in group where success {
                group.cancelAll()
                return true
            }
            return false
        }
    }
}
