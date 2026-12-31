import Foundation

// MARK: - Message payloads

/// Payload fields share the envelope's top-level JSON object. Adding a
/// case forces updates to the exhaustive encoding switches, but the decoder
/// switches on a string. Update both `BridgeEnvelopeWire.asBridgeMessage` and
/// `maximumLineByteCount(forWireType:)` or the new frames drop silently.
public enum BridgeMessage: Sendable, Equatable {
    case agentStatus(AgentStatus)
    case paneRename(title: String)
    case handoffNotify(HandoffNotify)
    case permissionRequest(PermissionRequest)
    case permissionDecision(PermissionDecision)
    case permissionResolved(PermissionResolved)
    case browserOpenRequest(BrowserOpenRequest)
    case browserOpenResult(BrowserOpenResult)

    /// Wire `type` discriminator.
    var wireType: String {
        switch self {
        case .agentStatus: "agent-status"
        case .paneRename: "pane-rename"
        case .handoffNotify: "handoff-notify"
        case .permissionRequest: "permission-request"
        case .permissionDecision: "permission-decision"
        case .permissionResolved: "permission-resolved"
        case .browserOpenRequest: "browser-open-request"
        case .browserOpenResult: "browser-open-result"
        }
    }

    /// A nil cap means the wire type is unknown and the frame must be dropped.
    static func maximumLineByteCount(forWireType type: String) -> Int? {
        switch type {
        case "agent-status", "pane-rename", "permission-resolved":
            4 * 1024
        case "handoff-notify", "permission-request", "permission-decision", "browser-open-request":
            8 * 1024
        case "browser-open-result":
            4 * 1024
        default:
            nil
        }
    }

    /// The largest cap any known type has (currently the 8 KiB bucket).
    /// `parse(data:)` checks the raw byte count against this *before* any
    /// `JSONDecoder` work — a single oversized line is rejected up front, and
    /// the tighter per-type cap (looked up from the decoded `type`) then
    /// gates the free-text validation. Derived from the two buckets above so
    /// the two numbers can't drift apart.
    static let maximumPossibleLineByteCount = max(4 * 1024, 8 * 1024)

    /// `title` and `path` reuse the pane-title and remote-path limits.
    /// The protocol bounds `tool`, `summary`, and `target` by the whole-frame
    /// byte cap, not additional per-field caps; scalar-safety still applies.
    public enum FieldLimit {
        public static let title = 200  // same semantic field as the local pane title.
        static let path = 1024  // matches AmxBackend.parseCwdOutput's remote-path bound.
        public static let browserURL = 4 * 1024
    }
}

public struct BrowserOpenRequest: Sendable, Equatable {
    public var url: String
    public var expiresAt: Double

    public init(url: String, expiresAt: Double) {
        self.url = url
        self.expiresAt = expiresAt
    }
}

public enum BrowserOpenOutcome: String, Sendable, Equatable, Codable {
    case opened
    case cancelled
    case copied
    case disabled
    case expired
    case disconnected
    case busy
    case failed
    case invalid
    case rateLimited = "rate-limited"
}

public struct BrowserOpenResult: Sendable, Equatable {
    public var inReplyTo: String
    public var outcome: BrowserOpenOutcome

    public init(inReplyTo: String, outcome: BrowserOpenOutcome) {
        self.inReplyTo = inReplyTo
        self.outcome = outcome
    }
}

public struct AgentStatus: Sendable, Equatable {
    public var source: AgentRuntimeSource
    public var kind: AgentKind?
    public var execution: AgentExecutionState?
    public var attentionReason: AttentionReason?
    public var phase: AgentRuntimePhase?
    public var providerSessionID: String?
    public var eventID: String?

    public init(
        source: AgentRuntimeSource,
        kind: AgentKind? = nil,
        execution: AgentExecutionState? = nil,
        attentionReason: AttentionReason? = nil,
        phase: AgentRuntimePhase? = nil,
        providerSessionID: String? = nil,
        eventID: String? = nil
    ) {
        self.source = source
        self.kind = kind
        self.execution = execution
        self.attentionReason = attentionReason
        self.phase = phase
        self.providerSessionID = providerSessionID
        self.eventID = eventID
    }
}

public struct HandoffNotify: Sendable, Equatable {
    public enum MediaKind: String, Sendable, Equatable, Codable {
        case image
        case file
    }

    public var path: String
    public var name: String?
    public var mediaKind: MediaKind
    public var bytes: Int?

    public init(path: String, name: String? = nil, mediaKind: MediaKind, bytes: Int? = nil) {
        self.path = path
        self.name = name
        self.mediaKind = mediaKind
        self.bytes = bytes
    }
}

public struct PermissionRequest: Sendable, Equatable {
    public var tool: String
    public var target: String
    public var summary: String?
    public var expiresAt: Double

    public init(tool: String, target: String, summary: String? = nil, expiresAt: Double) {
        self.tool = tool
        self.target = target
        self.summary = summary
        self.expiresAt = expiresAt
    }
}

public struct PermissionDecision: Sendable, Equatable {
    public enum Decision: String, Sendable, Equatable, Codable {
        case allow
        case deny
    }

    public enum Scope: String, Sendable, Equatable, Codable {
        case once
        case session
    }

    public var inReplyTo: String
    public var decision: Decision
    public var scope: Scope
    public var target: String

    public init(inReplyTo: String, decision: Decision, scope: Scope, target: String) {
        self.inReplyTo = inReplyTo
        self.decision = decision
        self.scope = scope
        self.target = target
    }
}

public struct PermissionResolved: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable, Codable {
        case expired
        case agentCancelled = "agent-cancelled"
        case connectionLost = "connection-lost"
        case overflow
    }

    public var inReplyTo: String
    public var reason: Reason

    public init(inReplyTo: String, reason: Reason) {
        self.inReplyTo = inReplyTo
        self.reason = reason
    }
}
