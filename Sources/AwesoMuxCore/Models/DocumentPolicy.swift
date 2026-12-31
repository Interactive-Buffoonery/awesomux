import Foundation

/// Durable ownership for documents whose backing file is regenerable app
/// storage. This stays present even when a newer or corrupted typed identity
/// cannot be decoded, so tolerant restoration never turns cache content into
/// an editable user document.
public enum GeneratedDocumentKind: String, Codable, Hashable, Sendable {
    case agentTranscript
    case branchChanges
    case pullRequest
    case githubIssue
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = Self(rawValue: (try? container.decode(String.self)) ?? "") ?? .unknown
    }
}

/// Durable read consent is separate from host/path provenance.
public enum RemoteDocumentReadPolicy: String, Codable, Hashable, Sendable {
    case declaredIdentity
    case confirmationRequired

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = Self(rawValue: (try? container.decode(String.self)) ?? "") ?? .confirmationRequired
    }

    public func preservingRestriction(of other: Self) -> Self {
        self == .confirmationRequired || other == .confirmationRequired
            ? .confirmationRequired : .declaredIdentity
    }
}

public enum DocumentPaneAssociationPolicy: Sendable, Equatable {
    /// Capture the session's active terminal when the caller has no target.
    case captureActivePaneWhenNil
    /// Store nil when the caller has no safe target.
    case preserveNil
}
