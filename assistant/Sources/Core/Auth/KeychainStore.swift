import Foundation
import Security

/// Errors surfaced by local credential storage.
///
/// The app no longer uses the macOS Keychain for the campus password: on an ad-hoc signed utility
/// every rebuild changes the code signature, and Keychain ACLs are bound to that signature, which
/// produced both a blocking authorisation dialog and `errSecDuplicateItem` on re-save. Credentials
/// now live in `LocalSecretStore` (machine-bound AES-GCM). This type remains as the shared error
/// domain for credential persistence.
public enum KeychainError: Error, Equatable, Sendable {
    case unexpectedStatus(OSStatus)
    case encodingFailed

    public var message: String {
        switch self {
        case .unexpectedStatus(let status):
            let text = SecCopyErrorMessageString(status, nil) as String? ?? "未知错误"
            return "本地存储错误 \(status)：\(text)"
        case .encodingFailed:
            return "本地存储写入失败"
        }
    }
}
