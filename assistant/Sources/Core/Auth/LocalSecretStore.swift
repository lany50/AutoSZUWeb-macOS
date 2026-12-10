import CryptoKit
import Foundation
import IOKit

/// Machine-bound local secret storage.
///
/// Why not the Keychain: this app is an ad-hoc signed personal utility, so every rebuild produces a
/// new code signature. A Keychain item's ACL is tied to the signing identity, which produced two
/// concrete failures in practice — a modal "wants to access your keychain" prompt that a background
/// auto-login can never answer, and `errSecDuplicateItem` when re-saving over the stale item.
///
/// This store instead keeps a single AES-GCM sealed JSON blob at
/// `~/Library/Application Support/SZUReservationAssistant/secrets-<namespace>.bin`
/// (mode 0600) whose symmetric key is derived from this Mac's IOPlatformUUID. Copying the file to
/// another machine yields nothing, and there is no prompt, no permission dialog, and no signature
/// coupling — saving and reading a password always works.
public final class LocalSecretStore: @unchecked Sendable {
    public struct Status: Sendable, Equatable {
        public let path: String
        public let itemCount: Int
    }

    private let directory: URL
    private let namespace: String
    private let lock = NSLock()
    private var cache: [String: String]?

    public init(directory: URL? = nil, namespace: String = "default") {
        let base = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directory = base.appendingPathComponent("SZUReservationAssistant", isDirectory: true)
        self.namespace = namespace
    }

    public var fileURL: URL {
        let safe = namespace.replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("secrets-\(safe).bin")
    }

    // MARK: - API

    public func value(for key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()[key]
    }

    @discardableResult
    public func setValue(_ value: String?, for key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var payload = loadLocked()
        if let value {
            payload[key] = value
        } else {
            payload.removeValue(forKey: key)
        }
        if persistLocked(payload) {
            cache = payload
            return true
        }
        return false
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        cache = [:]
        try? FileManager.default.removeItem(at: fileURL)
    }

    public func status() -> Status {
        lock.lock()
        defer { lock.unlock() }
        return Status(path: fileURL.path, itemCount: loadLocked().count)
    }

    // MARK: - Crypto

    private func loadLocked() -> [String: String] {
        if let cache { return cache }
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let box = try? AES.GCM.SealedBox(combined: data),
              let opened = try? AES.GCM.open(box, using: symmetricKey()),
              let decoded = try? JSONDecoder().decode([String: String].self, from: opened) else {
            cache = [:]
            return [:]
        }
        cache = decoded
        return decoded
    }

    private func persistLocked(_ payload: [String: String]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(payload)
            let sealed = try AES.GCM.seal(data, using: symmetricKey())
            guard let combined = sealed.combined else { return false }
            try combined.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
            return true
        } catch {
            return false
        }
    }

    private func symmetricKey() -> SymmetricKey {
        let seed = "\(Self.hardwareUUID())|\(namespace)|szu-reservation-secret-store-v1"
        return SymmetricKey(data: Data(SHA256.hash(data: Data(seed.utf8))))
    }

    private static func hardwareUUID() -> String {
        let matching = IOServiceMatching("IOPlatformExpertDevice")
        let expert = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard expert != 0 else { return "unknown-device" }
        defer { IOObjectRelease(expert) }
        guard let uuid = IORegistryEntryCreateCFProperty(
            expert,
            "IOPlatformUUID" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? String else {
            return "unknown-device"
        }
        return uuid
    }
}
