import Foundation

/// Transient banner shown after a one-tap booking so the result of a click is never ambiguous.
public struct BookingToast: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case success
        case failure
        case info
    }

    public let id: UUID
    public let kind: Kind
    public let title: String
    public let detail: String?
    public let followUpURL: URL?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: Kind,
        title: String,
        detail: String? = nil,
        followUpURL: URL? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.followUpURL = followUpURL
        self.createdAt = createdAt
    }
}
