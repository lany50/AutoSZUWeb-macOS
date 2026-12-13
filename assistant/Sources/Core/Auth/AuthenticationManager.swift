import Foundation
import Observation
import WebKit

public enum SessionAuthStatus: Equatable, Sendable {
    case notSignedIn
    case signedIn(accountHint: String?)
    case expired

    public var displayName: String {
        switch self {
        case .notSignedIn: return "未登录"
        case .signedIn(let hint):
            if let hint, !hint.isEmpty {
                return "已登录（\(hint)）"
            }
            return "已登录"
        case .expired: return "登录已失效"
        }
    }

    public var isSignedIn: Bool {
        if case .signedIn = self { return true }
        return false
    }
}

public struct SportsUserIdentity: Codable, Equatable, Sendable {
    public let userId: String
    public let userName: String

    public init(userId: String, userName: String) {
        self.userId = userId
        self.userName = userName
    }
}

/// Locally stored campus credentials.
/// Tier 1 is the macOS Keychain (`ThisDeviceOnly`); tier 2 is an AES-GCM file bound to this Mac.
/// Never written to source code, plaintext disk, or transmitted off-device.
public struct StoredCampusCredentials: Codable, Equatable, Sendable {
    public let campusCardNumber: String
    public let studentId: String
    public let password: String

    public var effectiveLibraryAccount: String {
        let trimmed = campusCardNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? studentId.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    public var effectiveCASAccount: String {
        let trimmed = studentId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? campusCardNumber.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    public init(campusCardNumber: String, studentId: String, password: String) {
        self.campusCardNumber = campusCardNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        self.studentId = studentId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
    }
}

/// Where the saved password lives. Only ever on this Mac.
public enum CredentialBackend: String, Sendable, Equatable {
    case localEncrypted
    case none

    public var displayName: String {
        switch self {
        case .localEncrypted: return "本机加密存储"
        case .none: return "未保存"
        }
    }
}

/// Manages local authentication state, machine-bound encrypted secrets and opt-in credentials
/// independently for the Library and Sports Venue systems.
@MainActor
@Observable
public final class AuthenticationManager {
    public private(set) var libraryAuthStatus: SessionAuthStatus = .notSignedIn
    public private(set) var sportsAuthStatus: SessionAuthStatus = .notSignedIn
    public private(set) var hasSavedCredentials: Bool = false
    /// An in-memory revision lets an open campus tab discard an old comparison
    /// even when the same campus card is saved with a different password.
    private(set) var credentialRevision: UInt64 = 0
    /// Which local store currently holds the saved password (shown in Settings).
    public private(set) var credentialBackend: CredentialBackend = .none
    /// Human-readable explanation when credential storage or retrieval degraded.
    public private(set) var credentialIssue: String?

    private let secrets: LocalSecretStore
    private let defaults: UserDefaults

    public static let libraryTokenAccount = "library.ic.session.token"
    public static let sportsPaymentPasswordAccount = "sports.payment.password"
    public static let storedCredentialsAccount = "campus.auto.login.credentials"

    private static let libraryHintKey = "auth.library.accountHint"
    private static let libraryAccNoKey = "auth.library.accNo"
    private static let sportsUserIdKey = "auth.sports.userId"
    private static let sportsUserNameKey = "auth.sports.userName"
    private static let hasCredentialsFlagKey = "auth.hasSavedCredentials"

    public init(
        localStore: LocalSecretStore = LocalSecretStore(),
        defaults: UserDefaults = .standard
    ) {
        self.secrets = localStore
        self.defaults = defaults
        self.hasSavedCredentials = defaults.bool(forKey: Self.hasCredentialsFlagKey)

        if let existingToken = secrets.value(for: Self.libraryTokenAccount),
           !existingToken.isEmpty {
            let hint = defaults.string(forKey: Self.libraryHintKey)
            self.libraryAuthStatus = .signedIn(accountHint: hint)
        }

        if let savedUserId = defaults.string(forKey: Self.sportsUserIdKey), !savedUserId.isEmpty {
            let savedName = defaults.string(forKey: Self.sportsUserNameKey)
            self.sportsAuthStatus = .signedIn(accountHint: savedName?.isEmpty == false ? savedName : savedUserId)
        }

        if hasSavedCredentials {
            if secrets.value(for: Self.storedCredentialsAccount) == nil {
                // The flag survived but the payload did not (fresh install, cleared storage).
                hasSavedCredentials = false
                defaults.set(false, forKey: Self.hasCredentialsFlagKey)
                credentialIssue = "本地保存的密码已失效，请重新填写一次"
            } else {
                credentialBackend = .localEncrypted
            }
        }
        migrateLegacyPaymentPassword()
    }

    // MARK: - Opt-in Local Credentials

    public func saveCredentials(_ credentials: StoredCampusCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        guard let json = String(data: data, encoding: .utf8) else {
            throw KeychainError.encodingFailed
        }
        guard secrets.setValue(json, for: Self.storedCredentialsAccount) else {
            credentialBackend = .none
            defaults.set(false, forKey: Self.hasCredentialsFlagKey)
            hasSavedCredentials = false
            credentialIssue = "无法写入本机加密存储，请检查磁盘权限"
            throw KeychainError.encodingFailed
        }
        // Credentials were explicitly replaced. Retire any pending portal action and saved school profile.
        CommunityPortal.invalidate(defaults: defaults)
        credentialBackend = .localEncrypted
        credentialIssue = nil
        defaults.set(true, forKey: Self.hasCredentialsFlagKey)
        hasSavedCredentials = true
        credentialRevision &+= 1
    }

    public func readCredentials() -> StoredCampusCredentials? {
        guard let json = secrets.value(for: Self.storedCredentialsAccount) else {
            if hasSavedCredentials {
                hasSavedCredentials = false
                defaults.set(false, forKey: Self.hasCredentialsFlagKey)
                credentialBackend = .none
                credentialIssue = "本地保存的密码已不存在，请重新填写"
            }
            return nil
        }
        credentialBackend = .localEncrypted
        guard let data = json.data(using: .utf8),
              let creds = try? JSONDecoder().decode(StoredCampusCredentials.self, from: data),
              !creds.password.isEmpty,
              (!creds.campusCardNumber.isEmpty || !creds.studentId.isEmpty) else {
            credentialIssue = "保存的账号信息不完整，请重新填写"
            return nil
        }
        hasSavedCredentials = true
        return creds
    }

    public func clearCredentials() {
        credentialRevision &+= 1
        CommunityPortal.invalidate(defaults: defaults)
        secrets.setValue(nil, for: Self.storedCredentialsAccount)
        defaults.set(false, forKey: Self.hasCredentialsFlagKey)
        hasSavedCredentials = false
        credentialBackend = .none
        credentialIssue = nil
    }

    /// Only a saved account that has matched inside its own school browser can sync records.
    var communityHistoryProfile: (id: UUID, accounts: [String], owner: String)? {
        guard defaults.bool(forKey: CommunityPortalLogin.historyEnabledKey),
              let idText = defaults.string(forKey: CommunityPortalLogin.profileKey), let id = UUID(uuidString: idText),
              let credentials = readCredentials(), let owner = CommunityPortalLogin.owner(credentials),
              defaults.string(forKey: CommunityPortalLogin.ownerKey) == owner else { return nil }
        return (id, CommunityPortalLogin.expectedAccounts(credentials), owner + "-" + id.uuidString)
    }

    // MARK: - Library Session

    public func readLibraryToken() -> String? {
        secrets.value(for: Self.libraryTokenAccount)
    }

    public func readLibraryAccNo() -> Int? {
        let value = defaults.integer(forKey: Self.libraryAccNoKey)
        return value > 0 ? value : nil
    }

    public func saveLibrarySession(token: String, accountHint: String?, accNo: Int?) {
        if readLibraryToken() != token {
            defaults.removeObject(forKey: Self.libraryAccNoKey)
            defaults.removeObject(forKey: Self.libraryHintKey)
        }
        secrets.setValue(token, for: Self.libraryTokenAccount)
        if let accountHint, !accountHint.isEmpty {
            defaults.set(accountHint, forKey: Self.libraryHintKey)
        }
        if let accNo, accNo > 0 {
            defaults.set(accNo, forKey: Self.libraryAccNoKey)
        }
        libraryAuthStatus = .signedIn(accountHint: accountHint ?? defaults.string(forKey: Self.libraryHintKey))
    }

    public func saveLibraryAccNo(_ accNo: Int) {
        if accNo > 0 {
            defaults.set(accNo, forKey: Self.libraryAccNoKey)
        }
    }

    public func markLibraryStatus(_ status: SessionAuthStatus) {
        libraryAuthStatus = status
    }

    public func clearLibrarySession() async {
        secrets.setValue(nil, for: Self.libraryTokenAccount)
        defaults.removeObject(forKey: Self.libraryHintKey)
        defaults.removeObject(forKey: Self.libraryAccNoKey)
        libraryAuthStatus = .notSignedIn
    }

    // MARK: - 支付密码（校园卡查询密码，默认身份证后六位）

    private func paymentKey(for account: String) -> String { "\(Self.sportsPaymentPasswordAccount).v2.\(account)" }

    private var paymentAccount: String? {
        if let identity = readSportsIdentity()?.userId, !identity.isEmpty { return identity }
        if let saved = readCredentials()?.effectiveCASAccount, !saved.isEmpty { return saved }
        return nil
    }

    private func migrateLegacyPaymentPassword() {
        guard let legacy = secrets.value(for: Self.sportsPaymentPasswordAccount),
              let stored = readCredentials(), let account = paymentAccount,
              [stored.campusCardNumber, stored.studentId].contains(account) else { return }
        if secrets.value(for: paymentKey(for: account)) != nil ||
            secrets.setValue(legacy, for: paymentKey(for: account)) {
            secrets.setValue(nil, for: Self.sportsPaymentPasswordAccount)
        }
    }

    public var paymentPassword: String? {
        guard let account = paymentAccount else { return nil }
        return secrets.value(for: paymentKey(for: account))
    }

    public var hasPaymentPassword: Bool { paymentPassword != nil }

    @discardableResult
    public func savePaymentPassword(_ value: String?) -> Bool {
        guard let account = paymentAccount else { return false }
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return secrets.setValue(trimmed.isEmpty ? nil : trimmed, for: paymentKey(for: account))
    }

    // MARK: - Sports Session

    public func readSportsIdentity() -> SportsUserIdentity? {
        guard let userId = defaults.string(forKey: Self.sportsUserIdKey), !userId.isEmpty else {
            return nil
        }
        let userName = defaults.string(forKey: Self.sportsUserNameKey) ?? ""
        return SportsUserIdentity(userId: userId, userName: userName)
    }

    public func saveSportsSession(identity: SportsUserIdentity) {
        defaults.set(identity.userId, forKey: Self.sportsUserIdKey)
        defaults.set(identity.userName, forKey: Self.sportsUserNameKey)
        let hint = identity.userName.isEmpty ? identity.userId : identity.userName
        sportsAuthStatus = .signedIn(accountHint: hint)
    }

    public func markSportsStatus(_ status: SessionAuthStatus) {
        sportsAuthStatus = status
    }

    public func clearSportsSession() async {
        defaults.removeObject(forKey: Self.sportsUserIdKey)
        defaults.removeObject(forKey: Self.sportsUserNameKey)
        sportsAuthStatus = .notSignedIn
    }

    public func clearLocalSessions(includeSavedCredentials: Bool = false) async {
        if !includeSavedCredentials { CommunityPortal.invalidate(defaults: defaults) }
        await clearLibrarySession()
        await clearSportsSession()
        if includeSavedCredentials {
            clearCredentials()
            secrets.removeAll()
        }
        CookieBridge.clearSharedCookies()
        let dataStore = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await dataStore.removeData(ofTypes: types, modifiedSince: .distantPast)
    }
}
