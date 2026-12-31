import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

/// Adapts validated bridge frames through the local `AgentRuntimeEvent` apply
/// path so dedupe, staleness, rename semantics, and rollup mapping stay shared.
/// Consent is read per event at apply time: disabling a provider after attach
/// must drop its next frame. Handoff notifications never access the filesystem.
struct BridgeAgentStatusAdapter: Sendable {
    /// Live consent read, synchronous on MainActor so settings cannot change
    /// between authorization and store mutation.
    private let consent: @MainActor @Sendable () -> AgentRuntimeConsent
    /// The shared local apply path, resolving the session correlation id to
    /// its store and pane.
    private let applyEvent: @MainActor @Sendable (_ event: AgentRuntimeEvent, _ session: String) -> Void
    /// Surfaces the remote inbox path and advisory metadata without transferring
    /// bytes or accessing the filesystem.
    private let surfaceHandoff: @MainActor @Sendable (_ notify: HandoffNotify, _ session: String) -> Void

    init(
        consent: @escaping @MainActor @Sendable () -> AgentRuntimeConsent,
        applyEvent: @escaping @MainActor @Sendable (_ event: AgentRuntimeEvent, _ session: String) -> Void,
        surfaceHandoff: @escaping @MainActor @Sendable (_ notify: HandoffNotify, _ session: String) -> Void
    ) {
        self.consent = consent
        self.applyEvent = applyEvent
        self.surfaceHandoff = surfaceHandoff
    }

    /// Read-model frames do not reply on the connection, so its generation is
    /// intentionally ignored. Permission lifecycle belongs to another consumer.
    var frameSink: BridgeConnectionSupervisor.FrameSink {
        { envelope, _ in await apply(envelope) }
    }

    func apply(_ envelope: BridgeEnvelope) async {
        await MainActor.run { applyOnMain(envelope) }
    }

    /// `BridgeEnvelope.parse` already validates free-text Unicode safety.
    ///
    /// Consent and application run back-to-back with no `await` between them, so
    /// no other MainActor work can interleave a settings change into the gap —
    /// the same atomicity the local surface's synchronous `applyAgentRuntimeEvent`
    /// has. (An `async` consent read followed by an `async` apply would open a
    /// suspension window where a just-revoked provider's frame could still land.)
    @MainActor
    private func applyOnMain(_ envelope: BridgeEnvelope) {
        switch envelope.message {
        case .agentStatus(let status):
            applyRuntimeEvent(runtimeEvent(from: status, envelope: envelope), session: envelope.session)

        case .paneRename(let title):
            applyRuntimeEvent(renameEvent(title: title, envelope: envelope), session: envelope.session)

        case .handoffNotify(let notify):
            // Path already passed `validatedRemotePath` (absolute, no
            // NUL/bidi/zero-width, length-bounded) at parse. Surface only —
            // never open/execute/read it.
            surfaceHandoff(notify, envelope.session)

        case .permissionRequest, .permissionDecision, .permissionResolved, .browserOpenRequest, .browserOpenResult:
            // Permission lifecycle is a separate seam (its own request map + UI);
            // this adapter is strictly the agent-status/rename/handoff read-model
            // translator. Dropping here is correct, not a gap.
            break
        }
    }

    @MainActor
    private func applyRuntimeEvent(_ event: AgentRuntimeEvent, session: String) {
        // Live, per-event, at apply time — identical to the local surface's
        // `applyAgentRuntimeEvent`. A file-drop provider (opencode/pi) disabled
        // in settings AFTER attach drops the NEXT frame precisely because this
        // reads current settings rather than a captured set.
        guard consent().allows(event) else { return }
        applyEvent(event, session)
    }

    /// Reconstructs the local-channel event from the bridge's flat `agent-status`
    /// payload. The bridge omits the local `state` field by design; `execution`
    /// and `attentionReason` are sent explicitly and `AgentState` is only ever a
    /// combined projection of those two, so nothing is lost. `title`/
    /// `documentPath` are agent-status-irrelevant (rename and file handoff are
    /// their own frame types). `ts` is the envelope's; the reducer's staleness
    /// guard clamps a future value to now.
    private func runtimeEvent(from status: AgentStatus, envelope: BridgeEnvelope) -> AgentRuntimeEvent {
        AgentRuntimeEvent(
            source: status.source,
            kind: status.kind,
            executionState: status.execution,
            attentionReason: status.attentionReason,
            state: nil,
            phase: status.phase,
            eventID: status.eventID,
            providerSessionID: status.providerSessionID,
            title: nil,
            documentPath: nil,
            timestamp: Date(timeIntervalSince1970: envelope.timestamp)
        )
    }

    /// `pane-rename` reuses the local `phase == .rename` path verbatim: the
    /// reducer resolves an empty title to a reset and a non-empty one to a pin,
    /// both after the shared dedupe/staleness guards. An ABSENT title never
    /// reaches here — `BridgeEnvelope.parse` drops a `pane-rename` frame with no
    /// `title`, so the "absent → drop" contract is enforced upstream at parse.
    ///
    /// `.unknown` source: a rename is not a file-drop-provider signal, so it must
    /// clear consent unconditionally, and `AgentRuntimeConsent.allows` returns
    /// true for `.unknown` + nil kind. `envelope.id` (the per-message UUID) is the
    /// dedupe key, matching the local channel's per-event `eventID`.
    private func renameEvent(title: String, envelope: BridgeEnvelope) -> AgentRuntimeEvent {
        AgentRuntimeEvent(
            source: .unknown,
            phase: .rename,
            eventID: envelope.id,
            title: title,
            timestamp: Date(timeIntervalSince1970: envelope.timestamp)
        )
    }
}
