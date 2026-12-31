import AwesoMuxBridgeProtocol
import Foundation

extension SessionStore {
    public func recordBrowserLaunchOrigin(_ url: URL, sessionID: TerminalSession.ID, paneID: TerminalPane.ID) {
        guard session(id: sessionID)?.layout.pane(id: paneID)?.isBrowser == true else { return }
        let origin = TerminalPane.loopbackBrowserOrigin(url.absoluteString)
        if mutatePane(sessionID: sessionID, paneID: paneID, { $0.browserOrigin = origin }) {
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }
    }

    @discardableResult
    public func setRemoteFileContext(
        _ context: RemoteFileContext?, sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID, expectedTerminalSessionID: TerminalSessionID
    ) -> Bool {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            pane.executionPlan == .local, pane.terminalSessionID == expectedTerminalSessionID
        else { return false }
        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { $0.remoteFileContext = context }
        if changed { commit(WorkspaceMutationEffect(riskSessionIDs: [sessionID])) }
        return changed
    }

    @discardableResult
    public func setRemoteForegroundLivenessSnapshot(
        _ snapshot: RemoteForegroundLivenessSnapshot?,
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            pane.remoteForegroundLivenessSnapshot = snapshot
        }
        if changed {
            commit(WorkspaceMutationEffect(riskSessionIDs: [sessionID]))
        }
        return changed
    }

    @discardableResult
    public func setRemoteForegroundLivenessGeneration(
        _ connectionGeneration: String?,
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            pane.remoteConnectionGeneration = connectionGeneration
            pane.remoteForegroundLivenessSnapshot = nil
        }
        if changed {
            commit(WorkspaceMutationEffect(riskSessionIDs: [sessionID]))
        }
        return changed
    }

    /// Flips a latched `.disconnected` pane to `.reconnecting`, keeping the
    /// captured target unchanged, right before a manual respawn attempt
    /// (`CommandBridgeEnactor.beginManualReconnect`). No-ops when the
    /// pane isn't currently `.disconnected` — doubles as the idempotence guard
    /// against a racing second click.
    @discardableResult
    public func markPaneRemoteReconnecting(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        guard
            case let .disconnected(context)? = session(id: sessionID)?
                .layout.pane(id: paneID)?.remoteReconnect
        else {
            return false
        }

        // Refresh from the pane's durable execution plan at dial time so the
        // recovery announcement names the host this pane actually dials.
        var newContext = context
        if let liveTarget = session(id: sessionID)?.layout.pane(id: paneID)?
            .executionPlan.remoteTarget
        {
            newContext.target = liveTarget
            newContext.dialedLocalRestart = false
        } else {
            newContext.dialedLocalRestart = true
        }

        return mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            pane.remoteReconnect = .reconnecting(newContext)
        }
    }

    /// Clears a pane's agent identity back to shell defaults (agentKind = .shell,
    /// execution state = shell initial state, attentionReason = nil) without
    /// touching title, cwd, terminalSessionID, or backend metadata. Called when
    /// the command-bridge detects a fresh daemon incarnation so a respawned shell
    /// doesn't inherit the dead incarnation's agent chrome.
    @discardableResult
    public func resetPaneAgentChromeToShell(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.resetPaneAgentChromeToShell(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        // The agent whose turn went unanswered is gone, so nothing can answer it
        // and no `.promptSubmit`/`.sessionEnd` will ever retract the mark. The
        // prune below cannot reach it either: this reset KEEPS the pane's
        // identity, so the pane stays in `livePaneIDs` and the intersection is a
        // no-op. Without this the workspace sits in Needs Input as a plain shell
        // — the exact dead-agent chrome this reset exists to strip.
        clearUnansweredTurn(paneIDs: [paneID])
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    /// Prepares an existing bridged pane for an in-place runtime reattach.
    ///
    /// This intentionally does not call `closePane`, recycle the pane, change
    /// focus, or rebuild the layout tree. The app-target surface lifecycle will
    /// consume the returned `terminalSessionID` by creating a fresh `amx attach`
    /// surface for the same pane identity.
    @discardableResult
    public func healCommandBridgePaneInPlace(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        metadata: TerminalBackendMetadata
    ) -> CommandBridgePaneHealResult? {
        guard let position = position(for: sessionID),
            var pane = session(id: sessionID)?.layout.pane(id: paneID)
        else {
            return nil
        }

        var changed = false
        if pane.terminalBackendMetadata != metadata {
            pane.terminalBackendMetadata = metadata
            changed = true
        }
        // Fold the reconnect-overlay clear in here so BOTH heal call sites (the
        // legacy exit-recovery branch and the status-driven respawn/reconnect)
        // un-stick a latched remote pane. The status `.attached` confirm covers
        // the manual reconnect path, but degraded mode — the status channel
        // failed to mint — recovers ONLY through heal, so without this the
        // overlay would sit "Reconnecting…" forever over a healthy pane.
        let clearedReconnect = clearingRemoteReconnect(&pane)
        changed = changed || clearedReconnect

        if changed {
            guard
                let layout = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
                    .layout
                    .replacingPane(id: paneID, with: .pane(pane))
            else {
                return nil
            }
            mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout = layout
            // A cleared `.error` changes quit-risk membership.
            if clearedReconnect {
                commit(WorkspaceMutationEffect(riskSessionIDs: [sessionID]))
            }
        }

        return CommandBridgePaneHealResult(sessionID: sessionID, pane: pane)
    }

    @discardableResult
    public func updateTerminalBackendMetadata(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        metadata: TerminalBackendMetadata
    ) -> Bool {
        guard let position = position(for: sessionID),
            var pane = session(id: sessionID)?.layout.pane(id: paneID)
        else {
            return false
        }

        guard pane.terminalBackendMetadata != metadata else {
            return true
        }

        pane.terminalBackendMetadata = metadata
        guard
            let layout = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
                .layout
                .replacingPane(id: paneID, with: .pane(pane))
        else {
            return false
        }

        mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout = layout
        reconcileLocalAPIAssignment(pane, workspaceID: sessionID)
        return true
    }
}
