import Foundation

public struct CachedEntry<Value: Codable & Sendable>: Codable, Sendable {
    public let savedAt: Date
    public let value: Value

    public init(savedAt: Date = Date(), value: Value) {
        self.savedAt = savedAt
        self.value = value
    }

    public func isStale(referenceDate: Date = Date(), maxAge: TimeInterval) -> Bool {
        referenceDate.timeIntervalSince(savedAt) > maxAge
    }
}

/// Local JSON cache stored under `Application Support/SZUReservationAssistant/cache`.
public final class CacheManager: Sendable {
    public let directoryURL: URL

    public init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directoryURL = appSupport
                .appendingPathComponent("SZUReservationAssistant", isDirectory: true)
                .appendingPathComponent("cache", isDirectory: true)
        }
    }

    public func save<Value: Codable & Sendable>(_ value: Value, forKey key: String, savedAt: Date = Date()) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let entry = CachedEntry(savedAt: savedAt, value: value)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entry)
        try data.write(to: fileURL(forKey: key), options: .atomic)
    }

    public func load<Value: Codable & Sendable>(_ type: Value.Type, forKey key: String) -> CachedEntry<Value>? {
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CachedEntry<Value>.self, from: data)
    }

    public func remove(forKey key: String) {
        try? FileManager.default.removeItem(at: fileURL(forKey: key))
    }

    public func clearAll() {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    private func fileURL(forKey key: String) -> URL {
        let safeKey = key.replacingOccurrences(of: "/", with: "_")
        return directoryURL.appendingPathComponent("\(safeKey).json")
    }
}
