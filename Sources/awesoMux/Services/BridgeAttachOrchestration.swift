import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import Observation

/// Pure attach decisions. Every outcome except cancellation must leave the
/// pane with a usable attach, even when the bridge is unavailable.
enum BridgeAttachDecision {
    /// Only a local-amx remote pane can use the bridge. A `.remoteZmx` pane's
    /// local carrier runs only SSH and would never read the published state.
    /// A missing command or a latched error leaves nothing to wrap.
    ///
    /// Shell activity and liveness still use the channel with every agent
    /// integration switched off.
    static func shouldRunPreflight(
        bridgeEnabled: Bool,
        executionPlan: PaneExecutionPlan,
        attachCommandAvailable: Bool,
        errorLatched: Bool
    ) -> Bool {
        guard case .ssh(let execution) = executionPlan,
            execution.persistenceOwner == .localAmx
        else {
            return false
        }
        return bridgeEnabled && attachCommandAvailable && !errorLatched
    }

    /// Degrade to the unmodified attach command without bridge environment
    /// variables. On cancellation the superseding attach owns the pane, so
    /// the caller must not create a surface.
    static func finalCommand(
        for outcome: BridgeAttachPreflight.Outcome,
        baseCommand: String
    ) -> String? {
        switch outcome {
        case .ready(_, let command):
            return command
        case .degraded:
            return baseCommand
        case .cancelled:
            return nil
        }
    }

    /// Attach assumes a compatible helper at this path. Installation or
    /// updates require user approval (ADR-0023 §4). As in `BridgeChannel.mint`,
    /// strip trailing slashes so a root home doesn't produce a leading `//`.
    static func helperPath(remoteHome: String) -> String {
        var home = remoteHome
        while home.hasSuffix("/") { home.removeLast() }
        return home + "/.awesomux/bin/awesomux-bridge-helper"
    }
}

extension AgentIntegrationsConfig {
    var anyProviderEnabled: Bool {
        claudeCode.enabled || codex.enabled || grok.enabled || openCode.enabled || piAgent.enabled
            || antigravity.enabled
    }
}

/// `GhosttyRuntime` stages each attach by token so the banner and focus
/// lookup keep using the live coordinator for the session until publication.
/// Rollback discards only the staged entry. Teardown clears the live slot
/// only if it still matches, so an old generation can't evict its successor.
@MainActor
@Observable
final class BridgeCoordinatorStore {
    /// A built-but-not-yet-committed attach generation's user-facing half: the
    /// permission coordinator the banner will show, plus the idempotent teardown
    /// that shuts the whole trio (connection actor + supervisor + coordinator)
    /// and self-evicts from both maps.
    struct StagedBridgeRuntime {
        let coordinator: BridgePermissionCoordinator
        let teardown: @Sendable () async -> Void
    }

    /// `@ObservationIgnored`: staging churn (bind, rollback, promotion) must not
    /// re-render the banner — only the `live` slot the banner reads does.
    @ObservationIgnored private var staged: [String: StagedBridgeRuntime] = [:]
    /// Observed: the banner + focus lookup reads `coordinator(for:)`, so
    /// `setLive`/`clearLive` re-render the pane that shows this session.
    private var live: [TerminalSessionID: BridgePermissionCoordinator] = [:]

    func stage(token: String, _ runtime: StagedBridgeRuntime) {
        staged[token] = runtime
    }

    /// Pulls a staged trio at the readiness commit. Removing it here is what
    /// makes the trio's own `discardStaged` a no-op afterward (promotion won).
    func takeStaged(token: String) -> StagedBridgeRuntime? {
        staged.removeValue(forKey: token)
    }

    /// Rollback path: a staged trio whose attach never committed. Idempotent.
    func discardStaged(token: String) {
        staged.removeValue(forKey: token)
    }

    /// The readiness commit: the banner now shows this generation's coordinator.
    func setLive(session: TerminalSessionID, coordinator: BridgePermissionCoordinator) {
        live[session] = coordinator
    }

    /// Compare-and-clear: only drop the live slot if it still names THIS
    /// coordinator. A re-mint replaces `live[session]` with the successor at its
    /// own readiness commit; the superseded generation's teardown then finds a
    /// different coordinator and leaves it, exactly as the ledger's
    /// `forget(_:ifMatches:)` protects the successor's socket path.
    func clearLive(session: TerminalSessionID, ifMatches coordinator: BridgePermissionCoordinator) {
        if live[session] === coordinator {
            live.removeValue(forKey: session)
        }
    }

    /// The banner + focus-command lookup: the current generation's coordinator
    /// for `session`, or nil when no bridge generation is live for it.
    func coordinator(for session: TerminalSessionID) -> BridgePermissionCoordinator? {
        live[session]
    }
}

/// Late-bound relay from a coordinator's fire-and-forget `sendDecision` to its
/// supervisor. The supervisor is built *after* the coordinator (the coordinator
/// is the supervisor's frame-sink target), so the reference is set once, on the
/// MainActor, right after construction. Weak so the router never keeps a
/// torn-down generation's supervisor alive. The bounded pending count prevents
/// an authenticated peer that stops reading from creating an unbounded number
/// of fire-and-forget decision tasks.
@MainActor
final class BridgeDecisionRouter {
    weak var supervisor: BridgeConnectionSupervisor?
    private var pendingCount = 0
    private var isClosing = false

    func enqueue(_ envelope: BridgeEnvelope, generation: BridgeConnectionActor.Generation) {
        guard pendingCount < BridgeTunables.outboundDecisionCap else {
            guard !isClosing else { return }
            isClosing = true
            Task { [weak self, weak supervisor] in
                await supervisor?.shutdown()
                await MainActor.run { self?.isClosing = false }
            }
            return
        }
        pendingCount += 1
        Task { [weak self, weak supervisor] in
            _ = await supervisor?.sendPermissionDecision(envelope: envelope, generation: generation)
            await MainActor.run { self?.pendingCount -= 1 }
        }
    }
}

// MARK: - GhosttyRuntime bridge trio assembly

extension GhosttyRuntime {
    @MainActor
    static func applyBridgeAgentStatus(
        _ event: AgentRuntimeEvent, sessionStore: SessionStore,
        sessionID: TerminalSession.ID, paneID: TerminalPane.ID, surfaceView: GhosttySurfaceNSView?
    ) {
        let previousReason = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.attentionReason
        guard
            sessionStore.applyAgentRuntimeEvent(
                event, to: sessionID, paneID: paneID, terminalIsFocused: surfaceView?.terminalIsFocused ?? false)
        else { return }
        surfaceView?.invalidateObservedCodexQuestion(
            in: sessionStore, at: PaneStoreWriteKey(sessionID: sessionID, paneID: paneID),
            previousAttentionReason: previousReason, sessionEnded: event.phase == .sessionEnd)
    }

    @MainActor
    static func updateBridgePermissionPromptAttention(
        sessionStore: SessionStore, sessionID: TerminalSession.ID, paneID: TerminalPane.ID,
        countDelta: Int, hasPending: Bool, surfaceView: GhosttySurfaceNSView? = nil
    ) {
        let previousReason = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.attentionReason
        sessionStore.updatePermissionPromptAttention(
            sessionID: sessionID, paneID: paneID, countDelta: countDelta, hasPending: hasPending)
        surfaceView?.invalidateObservedCodexQuestion(
            in: sessionStore, at: PaneStoreWriteKey(sessionID: sessionID, paneID: paneID), previousAttentionReason: previousReason)
    }

    /// The `makeListener` seam the placeholder in `BridgeAttachPreflight` left
    /// unwired: binds a real `BridgeConnectionActor`, stands up the
    /// supervisor + permission coordinator + read-model adapter, fans the
    /// supervisor's frames to both consumers, starts the accept loop, and stages
    /// the trio for the ready handler to promote. Captures only `Sendable` values
    /// (self, the store, ids) — never the AppKit view — so the `@Sendable`
    /// closure is clean; live pane context is resolved on the MainActor at use.
    @MainActor
    func makeBridgeListener(
        paneID: TerminalPane.ID,
        workspaceSessionID: TerminalSession.ID,
        sessionStore: SessionStore
    ) -> BridgeAttachPreflight.MakeListener {
        { [weak self] token, session in
            guard let self else {
                // Runtime gone: hand back an inert listener over a bare connection
                // actor. The preflight can still bind + return a socket path, so
                // the pane attaches; with no supervisor there is simply no frame
                // processing — the degraded-but-safe shape.
                let connection = try BridgeConnectionActor(
                    expectedToken: token,
                    expectedSession: session.rawValue
                )
                return BridgeAttachPreflight.PreparedListener(socketPath: connection.socketPath) {
                    await connection.shutdown()
                }
            }
            let built = try await self.buildStagedBridgeTrio(
                token: token,
                session: session,
                paneID: paneID,
                workspaceSessionID: workspaceSessionID,
                sessionStore: sessionStore
            )
            // Start the accept loop only after the drainer (supervisor) is wired,
            // so the very first frame is processed.
            await built.supervisor.start()
            return BridgeAttachPreflight.PreparedListener(
                socketPath: built.socketPath,
                shutdown: built.teardown
            )
        }
    }

    /// Disposal path for a COMMITTED (`.ready`) preflight outcome whose pane is
    /// gone or no longer creatable: the transport is already
    /// published (forward up, state file written, ledger advanced, trio staged),
    /// so it must be torn down through the registry — the one owner of the
    /// exact-path `-O cancel` + `rm` + trio shutdown — never just dropped.
    /// The stale generation is never installed as the registry's live entry:
    /// cleanup runs from its captured channel and staged teardown directly, so a
    /// successor already registered for the same session remains authoritative.
    @MainActor
    func discardCommittedBridgeGeneration(
        session: TerminalSessionID,
        channel: BridgeChannel,
        controlPath: String,
        remote: RemoteTarget
    ) async {
        let staged = bridgeCoordinatorStore.takeStaged(token: channel.token)
        let shutdown: @Sendable () async -> Void = staged?.teardown ?? { @Sendable in }
        let generation = BridgeGenerationRegistry.Generation(
            controlPath: controlPath,
            remote: remote,
            channel: channel,
            shutdown: shutdown
        )
        guard let registry = bridgeGenerationRegistry else {
            await generation.shutdown()
            return
        }
        await registry.discardCommitted(generation, for: session)
    }

    /// Promote only after publication. Preflight has already retired the
    /// previous transport, and the registry now owns teardown on close.
    @MainActor
    func promoteBridgeGeneration(
        session: TerminalSessionID,
        channel: BridgeChannel,
        controlPath: String,
        remote: RemoteTarget,
        helperPath: String
    ) {
        guard let staged = bridgeCoordinatorStore.takeStaged(token: channel.token) else {
            return
        }
        bridgeCoordinatorStore.setLive(session: session, coordinator: staged.coordinator)
        bridgeGenerationRegistry?.register(
            BridgeGenerationRegistry.Generation(
                controlPath: controlPath,
                remote: remote,
                channel: channel,
                shutdown: staged.teardown,
                helperPath: helperPath
            ),
            for: session
        )
        setRemoteLivenessGeneration(channel.token, for: session)
    }
}
