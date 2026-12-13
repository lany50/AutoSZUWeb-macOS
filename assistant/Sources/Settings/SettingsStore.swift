import Foundation
import Observation

public enum BackgroundMode: String, CaseIterable, Sendable {
    case full = "完整"
    case energySaving = "节能"
    case networkOnly = "仅校园网"
}

public enum LinkOpenBehavior: String, CaseIterable, Identifiable, Codable, Sendable {
    case builtInWebView
    case defaultBrowser

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .builtInWebView: return "应用内置窗口"
        case .defaultBrowser: return "系统默认浏览器"
        }
    }
}

/// Allows inspecting every required error / staleness UI state without faking real data
/// or silencing errors into "no availability".
public enum PrototypeStateSimulation: String, CaseIterable, Identifiable, Sendable {
    case normal
    case staleData
    case authExpired
    case campusNetworkRequired
    case serverError

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .normal: return "正常（模拟数据）"
        case .staleData: return "数据已过期"
        case .authExpired: return "登录已失效"
        case .campusNetworkRequired: return "无法连接校园网"
        case .serverError: return "接口异常"
        }
    }
}

@MainActor
@Observable
public final class SettingsStore {
    private let defaults: UserDefaults
    var preferencesDefaults: UserDefaults { defaults }

    public var backgroundMode: BackgroundMode {
        didSet { defaults.set(backgroundMode.rawValue, forKey: Keys.backgroundMode) }
    }

    public var requireFullDuration: Bool {
        didSet { defaults.set(requireFullDuration, forKey: Keys.requireFullDuration) }
    }

    public var reminderLeadMinutes: Int {
        didSet { defaults.set(reminderLeadMinutes, forKey: Keys.reminderLeadMinutes) }
    }

    public var endReminderEnabled: Bool {
        didSet { defaults.set(endReminderEnabled, forKey: Keys.endReminderEnabled) }
    }

    public var showCountdown: Bool {
        didSet { defaults.set(showCountdown, forKey: Keys.showCountdown) }
    }

    public var finderHotkey: Bool {
        didSet { defaults.set(finderHotkey, forKey: Keys.finderHotkey) }
    }

    public var defaultCampus: Campus {
        didSet { defaults.set(defaultCampus.rawValue, forKey: Keys.defaultCampus) }
    }

    public var linkOpenBehavior: LinkOpenBehavior {
        didSet { defaults.set(linkOpenBehavior.rawValue, forKey: Keys.linkOpenBehavior) }
    }

    /// 0 means manual refresh only; otherwise interval in minutes (e.g. 5 / 10 / 15).
    public var autoRefreshMinutes: Int {
        didSet { defaults.set(autoRefreshMinutes, forKey: Keys.autoRefreshMinutes) }
    }

    public var useOffCampusLibraryProxy: Bool {
        didSet { defaults.set(useOffCampusLibraryProxy, forKey: Keys.useOffCampusLibraryProxy) }
    }

    public var autoLoginEnabled: Bool {
        didSet { defaults.set(autoLoginEnabled, forKey: Keys.autoLoginEnabled) }
    }

    /// 单击即提交预约（按住 ⌥ 仍然会弹出确认面板）。
    public var oneTapBookingEnabled: Bool {
        didSet { defaults.set(oneTapBookingEnabled, forKey: Keys.oneTapBookingEnabled) }
    }

    /// 预约成功后自动打开支付窗口（唯一的人工步骤是输入图形验证码）。
    public var autoOpenPaymentAfterBooking: Bool {
        didSet { defaults.set(autoOpenPaymentAfterBooking, forKey: Keys.autoOpenPaymentAfterBooking) }
    }

    public var remindersEnabled: Bool {
        didSet { defaults.set(remindersEnabled, forKey: Keys.remindersEnabled) }
    }

    /// 图书馆一键预约默认时长（分钟），会被场馆自身的最小/最大规则夹紧。
    public var defaultBookingMinutes: Int {
        didSet { defaults.set(defaultBookingMinutes, forKey: Keys.defaultBookingMinutes) }
    }

    public private(set) var sportsFunding: SportsFundingSnapshot?

    /// Legacy field kept so older preference files keep loading.
    public var cachedSportsFundingBalance: String? {
        get { sportsFunding?.amount }
        set {
            guard let newValue, let normalised = SportsFundingSnapshot.normalizeAmount(newValue) else {
                sportsFunding = nil
                return
            }
            sportsFunding = SportsFundingSnapshot(
                amount: normalised,
                rawText: newValue,
                source: .manual,
                updatedAt: Date()
            )
        }
    }

    public var sportsFundingUpdatedAt: Date? { sportsFunding?.updatedAt }

    /// Phase 1 prototype-only per-module state simulation toggles for manual verification.
    public var librarySimulation: PrototypeStateSimulation = .normal
    public var sportsSimulation: PrototypeStateSimulation = .normal

    private enum Keys {
        static let backgroundMode = "settings.backgroundMode"
        static let requireFullDuration = "settings.requireFullDuration"
        static let reminderLeadMinutes = "settings.reminderLeadMinutes"
        static let endReminderEnabled = "settings.endReminderEnabled"
        static let showCountdown = "settings.showCountdown"
        static let finderHotkey = "settings.finderHotkey"
        static let defaultCampus = "settings.defaultCampus"
        static let linkOpenBehavior = "settings.linkOpenBehavior"
        static let autoRefreshMinutes = "settings.autoRefreshMinutes"
        static let useOffCampusLibraryProxy = "settings.useOffCampusLibraryProxy"
        static let autoLoginEnabled = "settings.autoLoginEnabled"
        static let oneTapBookingEnabled = "settings.directBookingOptIn.v2"
        static let remindersEnabled = "settings.remindersEnabled"
        static let autoOpenPaymentAfterBooking = "settings.autoOpenPaymentAfterBooking"
        static let defaultBookingMinutes = "settings.defaultBookingMinutes"
        static let sportsFunding = "settings.sportsFunding.snapshot"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        backgroundMode = defaults.string(forKey: Keys.backgroundMode).flatMap(BackgroundMode.init(rawValue:)) ?? .full
        requireFullDuration = defaults.bool(forKey: Keys.requireFullDuration)
        reminderLeadMinutes = defaults.object(forKey: Keys.reminderLeadMinutes) as? Int ?? 15
        endReminderEnabled = defaults.bool(forKey: Keys.endReminderEnabled)
        showCountdown = defaults.object(forKey: Keys.showCountdown) as? Bool ?? true
        finderHotkey = defaults.bool(forKey: Keys.finderHotkey)
        let savedCampus = defaults.string(forKey: Keys.defaultCampus).flatMap(Campus.init(rawValue:)) ?? .yuehai
        let savedLink = defaults.string(forKey: Keys.linkOpenBehavior).flatMap(LinkOpenBehavior.init(rawValue:)) ?? .builtInWebView
        let savedInterval = defaults.object(forKey: Keys.autoRefreshMinutes) as? Int ?? 10
        let savedProxy = defaults.bool(forKey: Keys.useOffCampusLibraryProxy)
        let savedAutoLogin = defaults.object(forKey: Keys.autoLoginEnabled) as? Bool ?? true
        let savedOneTap = defaults.object(forKey: Keys.oneTapBookingEnabled) as? Bool ?? false
        let savedReminders = defaults.object(forKey: Keys.remindersEnabled) as? Bool ?? true
        let savedAutoPay = defaults.object(forKey: Keys.autoOpenPaymentAfterBooking) as? Bool ?? true
        let savedMinutes = defaults.object(forKey: Keys.defaultBookingMinutes) as? Int ?? 120

        self.defaultCampus = savedCampus
        self.linkOpenBehavior = savedLink
        self.autoRefreshMinutes = savedInterval
        self.useOffCampusLibraryProxy = savedProxy
        self.autoLoginEnabled = savedAutoLogin
        self.oneTapBookingEnabled = savedOneTap
        self.remindersEnabled = savedReminders
        self.autoOpenPaymentAfterBooking = savedAutoPay
        self.defaultBookingMinutes = savedMinutes

        if let data = defaults.data(forKey: Keys.sportsFunding),
           let snapshot = try? JSONDecoder().decode(SportsFundingSnapshot.self, from: data) {
            self.sportsFunding = snapshot.source == .ehallVenueAccount ? nil : snapshot
        }
    }

    public func updateSportsFunding(amount: String, rawText: String, source: SportsFundingSource) {
        guard let normalised = SportsFundingSnapshot.normalizeAmount(amount) else { return }
        let snapshot = SportsFundingSnapshot(
            amount: normalised,
            rawText: rawText,
            source: source,
            updatedAt: Date()
        )
        setSportsFunding(snapshot)
    }

    public func setSportsFunding(_ snapshot: SportsFundingSnapshot?) {
        sportsFunding = snapshot
        if let snapshot, let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Keys.sportsFunding)
        } else {
            defaults.removeObject(forKey: Keys.sportsFunding)
        }
    }
}
