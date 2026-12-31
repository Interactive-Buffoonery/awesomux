import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import Observation

extension GhosttyRuntime {
    /// Builds one generation's supervisor + coordinator + adapter, fans the
    /// sinks, and stages the trio by token. Returns the supervisor (to start) and
    /// the socket path (to point the forward at). The `teardown` it stages is the
    /// single idempotent shutdown both the make-before-break rollback/break-old
    /// (via `PreparedListener.shutdown`) and the registry (genuine close, via the
    /// generation's `shutdown`) run.
    @MainActor
    func buildStagedBridgeTrio(
        token: String,
        session: TerminalSessionID,
        paneID: TerminalPane.ID,
        workspaceSessionID: TerminalSession.ID,
        sessionStore: SessionStore
    ) throws -> StagedBridgeTrio {
        let connection = try BridgeConnectionActor(
            expectedToken: token,
            expectedSession: session.rawValue
        )

        let router = BridgeDecisionRouter()
        let target = BridgeTarget(session: session, paneID: paneID, workspaceSessionID: workspaceSessionID, sessionStore: sessionStore)
        let coordinator = makePermissionCoordinator(token: token, target: target, router: router)
        let adapter = makeStatusAdapter(target: target)
        let browser = makeBrowserCoordinator(token: token, target: target, router: router)
        let frameSink = makeFrameSink(adapter: adapter, coordinator: coordinator)
        let connectionLostSink: BridgeConnectionSupervisor.ConnectionLostSink = { [weak coordinator] _ in
            // A replacement `hello` closed the old connection WITHIN this
            // generation: default-deny its pendings locally, write nothing to the
            // dead fd. The generation's socket/forward are unchanged, so the
            // registry is untouched — a whole-generation teardown is its job,
            // driven by the discard hook / enactor teardown parity, not this.
            await coordinator?.handleConnectionLost()
        }

        let supervisor = BridgeConnectionSupervisor(
            connectionActor: connection,
            expectedToken: token,
            expectedSession: session.rawValue,
            frameSink: frameSink,
            connectionLostSink: connectionLostSink,
            browserRequestSink: { envelope, generation in
                await browser.receive(envelope, generation: generation)
            },
            browserConnectionLostSink: { generation in
                await browser.connectionLost(generation)
            }
        )
        router.supervisor = supervisor

        let store = bridgeCoordinatorStore
        let teardown: @Sendable () async -> Void = {
            await supervisor.shutdown()
            await MainActor.run {
                coordinator.teardownState()
                browser.teardown()
                store.discardStaged(token: token)
                store.clearLive(session: session, ifMatches: coordinator)
            }
        }

        store.stage(
            token: token,
            BridgeCoordinatorStore.StagedBridgeRuntime(coordinator: coordinator, teardown: teardown)
        )
        return StagedBridgeTrio(supervisor: supervisor, socketPath: connection.socketPath, teardown: teardown)
    }

    struct StagedBridgeTrio {
        let supervisor: BridgeConnectionSupervisor
        let socketPath: String
        let teardown: @Sendable () async -> Void
    }

    private struct BridgeTarget {
        let session: TerminalSessionID
        let paneID: TerminalPane.ID
        let workspaceSessionID: TerminalSession.ID
        let sessionStore: SessionStore
    }

    private func makeFrameSink(adapter: BridgeAgentStatusAdapter, coordinator: BridgePermissionCoordinator)
        -> BridgeConnectionSupervisor.FrameSink
    {
        { envelope, generation in
            switch envelope.message {
            case .agentStatus, .paneRename, .handoffNotify:
                await adapter.frameSink(envelope, generation)
            case .permissionRequest, .permissionResolved:
                await coordinator.frameSink(envelope, generation)
            case .permissionDecision, .browserOpenRequest, .browserOpenResult:
                break
            }
        }
    }

    private func makePermissionCoordinator(token: String, target: BridgeTarget, router: BridgeDecisionRouter) -> BridgePermissionCoordinator
    {
        let session = target.session
        let paneID = target.paneID
        let workspaceSessionID = target.workspaceSessionID
        let sessionStore = target.sessionStore
        return BridgePermissionCoordinator(
            expectedToken: token,
            expectedSession: session.rawValue,
            paneTitle: { [weak sessionStore] in
                sessionStore?.session(id: workspaceSessionID)?.layout.pane(id: paneID)?.title ?? ""
            },
            paneDescriptor: { [weak sessionStore] in
                TerminalAccessibilityAnnouncer.paneDescriptor(
                    for: paneID,
                    in: sessionStore?.session(id: workspaceSessionID)
                )
            },
            sendDecision: { [router] envelope, generation in
                router.enqueue(envelope, generation: generation)
            },
            permissionEnabled: { [weak self] in
                // Read live so turning off all providers stops permission
                // prompts without disabling the rest of the bridge.
                self?.agentIntegrations.anyProviderEnabled ?? false
            },
            pendingCountChanged: { [weak self, weak sessionStore] oldCount, newCount in
                guard let sessionStore else { return }
                Self.updateBridgePermissionPromptAttention(
                    sessionStore: sessionStore, sessionID: workspaceSessionID, paneID: paneID,
                    countDelta: newCount - oldCount, hasPending: newCount > 0,
                    surfaceView: self?.cachedSurfaceView(for: paneID))
            }
        )
    }

    private func makeStatusAdapter(target: BridgeTarget) -> BridgeAgentStatusAdapter {
        let paneID = target.paneID
        let workspaceSessionID = target.workspaceSessionID
        let sessionStore = target.sessionStore
        return BridgeAgentStatusAdapter(
            consent: { [weak self] in
                AgentRuntimeConsent(
                    enabledFileDropSources: AgentRuntimeConsent.enabledFileDropSources(
                        from: self?.agentIntegrations ?? .defaultValue
                    )
                )
            },
            applyEvent: { [weak self, weak sessionStore] event, _ in
                guard let sessionStore else { return }
                // Live focus read: the frame's `session` already matched the
                // pane at handshake, so we apply straight to the bound pane
                // rather than re-resolving the terminal session id.
                Self.applyBridgeAgentStatus(
                    event, sessionStore: sessionStore, sessionID: workspaceSessionID, paneID: paneID,
                    surfaceView: self?.cachedSurfaceView(for: paneID))
            },
            surfaceHandoff: { _, _ in
                // Handoff byte transfer and inbox surfacing are not wired here.
            }
        )
    }

    private func makeBrowserCoordinator(token: String, target: BridgeTarget, router: BridgeDecisionRouter) -> RemoteBrowserCoordinator {
        let session = target.session
        let paneID = target.paneID
        let workspaceSessionID = target.workspaceSessionID
        let sessionStore = target.sessionStore
        // Route each frame to its owning consumer before hopping to MainActor,
        // avoiding duplicate hops for frequent status heartbeats.
        // `permissionDecision` is app-to-helper and never arrives inbound.
        let browserTarget = sessionStore.session(id: workspaceSessionID)?.layout.pane(id: paneID)?.executionPlan.remoteTarget
        return RemoteBrowserCoordinator(
            token: token,
            session: session.rawValue,
            settings: remoteBrowserSettingsStore,
            destination: { [weak sessionStore] in
                guard let browserTarget,
                    let pane = sessionStore?.session(id: workspaceSessionID)?.layout.pane(id: paneID),
                    pane.terminalSessionID == session,
                    case .ssh(let execution) = pane.executionPlan,
                    execution.persistenceOwner == .localAmx,
                    execution.target == browserTarget
                else { return nil }
                return execution.target.sshDestination
            },
            window: { [weak self] in self?.cachedSurfaceView(for: paneID)?.window },
            isConnected: { [router] generation in
                await router.supervisor?.isBrowserGenerationActive(generation) ?? false
            },
            reply: { [router] envelope, generation in
                _ = await router.supervisor?.sendBrowserResult(envelope: envelope, generation: generation)
            }
        )
    }
}
