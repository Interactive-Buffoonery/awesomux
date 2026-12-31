import Foundation
import UnicodeHygiene

/// A decoded `awesomux-bridge-v1` frame — the versioned envelope every
/// non-handshake message on the remote agent bridge socket carries.
///
/// Decode drops the frame (`nil`) rather than coercing an unrecognized
/// `type`/`v`, an oversized line, or a hostile free-text field into
/// something plausible — the same discipline `AmxStatusEvent` uses for the
/// local side channel. Every helper frame is untrusted input (a compromised
/// or buggy remote helper), so a synthesized fallback here could forge an
/// agent-status update or a permission decision.
public struct BridgeEnvelope: Sendable, Equatable {
    public static let supportedVersion = 1

    public let token: String
    public let session: String
    public let id: String
    public let ts: Double
    public let message: BridgeMessage

    public init(token: String, session: String, id: String, ts timestamp: Double, message: BridgeMessage) {
        self.token = token
        self.session = session
        self.id = id
        self.ts = timestamp
        self.message = message
    }

    private static let decoder = JSONDecoder()
    private static let encoder = JSONEncoder()

    // MARK: - Decoding

    public static func parse(line: String) -> BridgeEnvelope? {
        guard let data = line.data(using: .utf8) else {
            return nil
        }
        return parse(data: data)
    }

    /// Single-decode parse. An earlier version decoded a minimal `Header`
    /// (just `v`/`type`) first so the per-type byte cap could be checked
    /// before the full `BridgeEnvelopeWire` decode — but `JSONDecoder` tokenizes the
    /// *whole* input buffer regardless of how few fields the target declares,
    /// so that first decode was a second full tokenization pass buying almost
    /// nothing. The raw `data.count` check runs first against the largest cap
    /// any type can have, so a hostile multi-megabyte line is rejected before
    /// `JSONDecoder` ever runs; the tighter per-type cap is then checked on
    /// the decoded `type` *before* `asBridgeMessage`'s free-text validation
    /// (the genuinely expensive, security-sensitive step) ever touches an
    /// oversized-for-its-type frame. `BridgeEnvelopeWire`'s own decode is only tokenization,
    /// already bounded by the raw check, so it is safe to run before the
    /// per-type cap gate.
    public static func parse(data: Data) -> BridgeEnvelope? {
        guard data.count <= BridgeMessage.maximumPossibleLineByteCount,
            let wire = try? decoder.decode(BridgeEnvelopeWire.self, from: data),
            wire.version == supportedVersion,
            let cap = BridgeMessage.maximumLineByteCount(forWireType: wire.type),
            data.count <= cap,
            let message = wire.asBridgeMessage
        else {
            return nil
        }

        return BridgeEnvelope(token: wire.token, session: wire.session, id: wire.id, ts: wire.timestamp, message: message)
    }

    // MARK: - Encoding

    /// Payload initializers don't validate untrusted fields. Round-trip
    /// the flat JSON line through `parse` before sending it so the encoder
    /// can't emit a frame the receiver would drop.
    public func encodedLine() throws -> String {
        let data = try Self.encoder.encode(BridgeEnvelopeWire(envelope: self))
        guard let line = String(data: data, encoding: .utf8), Self.parse(line: line) == self else {
            throw EncodingError.invalidValue(
                self,
                EncodingError.Context(codingPath: [], debugDescription: "BridgeEnvelope failed its own round-trip validation")
            )
        }
        return line
    }
}

// MARK: - Wire representation

/// A JSON string field whose wrong-typed value strips the field instead of
/// throwing out of the enclosing frame's decode.
///
/// `providerSessionID` rides on agent-status frames whose execution/attention
/// transition is load-bearing, so a numeric or array value must cost the field
/// and nothing else — the same rule `AgentRuntimeEvent.Payload` applies to the
/// local event-file path. Deliberately a local copy of that (private) type
/// rather than a lifted shared one: `AwesoMuxCore` sits ABOVE this module so
/// the dependency only runs one way, its copy is `Decodable`-only while the
/// wire struct must re-encode too, and the shim is smaller than the public API
/// surface sharing it would add here.
private struct LenientString: Codable {
    var value: String?

    init(_ value: String?) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(String.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

private struct BridgeEnvelopeWire: Codable {
    var version: Int
    var type: String
    var token: String
    var session: String
    var id: String
    var timestamp: Double

    // agent-status
    var source: AgentRuntimeSource?
    var kind: AgentKind?
    var execution: AgentExecutionState?
    var attentionReason: AttentionReason?
    var phase: AgentRuntimePhase?
    var providerSessionID: LenientString?
    var eventID: String?

    // pane-rename
    var title: String?

    // handoff-notify
    var path: String?
    var name: String?
    var mediaKind: HandoffNotify.MediaKind?
    var bytes: Int?

    // permission-request
    var tool: String?
    var target: String?
    var summary: String?
    var expiresAt: Double?

    // permission-decision / permission-resolved
    var inReplyTo: String?
    var decision: PermissionDecision.Decision?
    var scope: PermissionDecision.Scope?
    var reason: PermissionResolved.Reason?

    // browser-open-request / browser-open-result
    var url: String?
    var outcome: BrowserOpenOutcome?

    enum CodingKeys: String, CodingKey {
        case version = "v"
        case timestamp = "ts"
        case type, token, session, id
        case source, kind, execution, attentionReason, phase, providerSessionID
        case eventID, title, path, name, mediaKind, bytes
        case tool, target, summary, expiresAt, inReplyTo, decision
        case scope, reason, url, outcome
    }

    init(envelope: BridgeEnvelope) {
        version = BridgeEnvelope.supportedVersion
        type = envelope.message.wireType
        token = envelope.token
        session = envelope.session
        id = envelope.id
        timestamp = envelope.ts

        switch envelope.message {
        case .agentStatus(let payload):
            source = payload.source
            kind = payload.kind
            execution = payload.execution
            attentionReason = payload.attentionReason
            phase = payload.phase
            providerSessionID = payload.providerSessionID.map(LenientString.init)
            eventID = payload.eventID
        case .paneRename(let value):
            title = value
        case .handoffNotify(let payload):
            path = payload.path
            name = payload.name
            mediaKind = payload.mediaKind
            bytes = payload.bytes
        case .permissionRequest(let payload):
            tool = payload.tool
            target = payload.target
            summary = payload.summary
            expiresAt = payload.expiresAt
        case .permissionDecision(let payload):
            inReplyTo = payload.inReplyTo
            decision = payload.decision
            scope = payload.scope
            target = payload.target
        case .permissionResolved(let payload):
            inReplyTo = payload.inReplyTo
            reason = payload.reason
        case .browserOpenRequest(let payload):
            url = payload.url
            expiresAt = payload.expiresAt
        case .browserOpenResult(let payload):
            inReplyTo = payload.inReplyTo
            outcome = payload.outcome
        }
    }
}

private extension BridgeEnvelopeWire {
    /// Validates and builds the typed payload for `type`. Returns `nil` —
    /// never a coerced/best-effort payload — when a required field is
    /// missing, a free-text field fails scalar-safety or its length cap, or
    /// `type` itself is unrecognized (belt-and-braces: `parse(data:)`
    /// already rejected unknown types via the byte-cap lookup, but this
    /// keeps the builder correct if ever called directly).
    var asBridgeMessage: BridgeMessage? {
        switch type {
        case "agent-status":
            guard let source else { return nil }
            return .agentStatus(
                AgentStatus(
                    source: source,
                    kind: kind,
                    execution: execution,
                    attentionReason: attentionReason,
                    phase: phase,
                    // Unlike the free-text fields below, a hostile session id
                    // strips just the field instead of dropping the frame: the
                    // frame's execution/attention transition is load-bearing
                    // and a remote host must not be able to suppress it by
                    // attaching a bad id. A wrong-TYPED id is stripped a step
                    // earlier, by `LenientString`, for the same reason.
                    providerSessionID: source.validatedProviderSessionID(providerSessionID?.value),
                    eventID: eventID
                )
            )

        case "pane-rename":
            // An absent title is dropped; empty string is the valid
            // "reset to live terminal title" request, so `nil`-vs-"" is
            // load-bearing and must not collapse to a single default.
            guard let title,
                let validated = Self.validatedFreeText(title, maxLength: BridgeMessage.FieldLimit.title)
            else { return nil }
            return .paneRename(title: validated)

        case "handoff-notify":
            guard let path,
                let validatedPath = Self.validatedRemotePath(path),
                let mediaKind
            else { return nil }
            // `name` is advisory display text (a basename), but it's still
            // shown to the user next to the path — a bidi override here is
            // the classic RLO filename-spoofing trick (a name that renders
            // as "invoice.png" but is actually "invoice[RLO]gnp.exe"), so it
            // gets the same scalar-safety fence as every other displayed
            // free-text field, present-but-hostile drops the whole frame.
            let validatedName: String?
            if let name {
                guard let validated = Self.validatedFreeText(name) else { return nil }
                validatedName = validated
            } else {
                validatedName = nil
            }
            return .handoffNotify(HandoffNotify(path: validatedPath, name: validatedName, mediaKind: mediaKind, bytes: bytes))

        case "permission-request":
            guard let tool,
                let validatedTool = Self.validatedFreeText(tool),
                let target,
                let validatedTarget = Self.validatedFreeText(target),
                let expiresAt
            else { return nil }
            // A present-but-hostile `summary` drops the whole frame rather
            // than silently blanking it: substituting "no summary" for a
            // rejected one is itself a soft coercion, the exact thing the
            // drop-never-coerce rule forbids.
            let validatedSummary: String?
            if let summary {
                guard let validated = Self.validatedFreeText(summary) else {
                    return nil
                }
                validatedSummary = validated
            } else {
                validatedSummary = nil
            }
            return .permissionRequest(
                PermissionRequest(tool: validatedTool, target: validatedTarget, summary: validatedSummary, expiresAt: expiresAt)
            )

        case "permission-decision":
            guard let inReplyTo,
                let decision,
                let scope,
                let target,
                let validatedTarget = Self.validatedFreeText(target)
            else { return nil }
            return .permissionDecision(
                PermissionDecision(inReplyTo: inReplyTo, decision: decision, scope: scope, target: validatedTarget)
            )

        case "permission-resolved":
            guard let inReplyTo, let reason else { return nil }
            return .permissionResolved(PermissionResolved(inReplyTo: inReplyTo, reason: reason))

        case "browser-open-request":
            guard let url,
                let validatedURL = Self.validatedFreeText(url, maxLength: BridgeMessage.FieldLimit.browserURL),
                !validatedURL.isEmpty,
                let expiresAt,
                expiresAt.isFinite
            else { return nil }
            return .browserOpenRequest(BrowserOpenRequest(url: validatedURL, expiresAt: expiresAt))

        case "browser-open-result":
            guard let inReplyTo, !inReplyTo.isEmpty, let outcome else { return nil }
            return .browserOpenResult(BrowserOpenResult(inReplyTo: inReplyTo, outcome: outcome))

        default:
            return nil
        }
    }

    /// Apply the path-safety checks to free text too. The frame byte cap
    /// bounds fields without a tighter limit of their own.
    fileprivate static func validatedFreeText(_ raw: String) -> String? {
        UnicodeHygiene.containsUnsafePathScalars(raw) ? nil : raw
    }

    fileprivate static func validatedFreeText(_ raw: String, maxLength: Int) -> String? {
        guard raw.utf8.count <= maxLength, let validated = validatedFreeText(raw) else {
            return nil
        }
        return validated
    }

    /// `path` gets the free-text checks above plus the "plausible absolute
    /// path" fence from `AmxBackend.parseCwdOutput`: an absolute prefix,
    /// since a relative path is meaningless without the remote's cwd.
    fileprivate static func validatedRemotePath(_ raw: String) -> String? {
        guard raw.hasPrefix("/"), let validated = validatedFreeText(raw, maxLength: BridgeMessage.FieldLimit.path) else {
            return nil
        }
        return validated
    }
}
