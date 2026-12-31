import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import OSLog
import UnicodeHygiene

extension CommandBridgeEnactor {
    // MARK: - Ingress: status feed

    /// Mint and arm the status watcher for a freshly-built bridge attach.
    /// Called from the `.bridgeAttach` lifecycle path. Replaces any prior
    /// watcher (a previous attach for the same pane) so only one feed is live.
    func beginStatusWatch(channel: AmxStatusChannel?, recoveryExpectationToken: UUID? = nil) {
        // Drop a stale watcher before handling the new channel. This matters
        // even when the new attach is the legacy/no-status path.
        statusWatcher?.stop()
        statusWatcher = nil
        statusChannel = nil

        guard let channel else {
            return
        }
        statusChannel = channel
        // `onEvents` is declared `@MainActor` by the watcher, and the watcher
        // dispatches on the main queue, so the callback already runs on the
        // main actor — no hop needed here. The `[weak self]` capture keeps the
        // watcher from extending the enactor's lifetime.
        let watcher = AmxStatusFileWatcher(channel: channel) { [weak self] events in
            self?.handleStatusEvents(
                events, recoveryExpectationToken: recoveryExpectationToken
            )
        }
        statusWatcher = watcher
        watcher.start()
    }

    /// Consume status events on the main actor: an `attached` records the daemon
    /// incarnation (fresh-vs-reconnect) and arms an uptime-gated budget refill; a
    /// `session-end` records the reason the process-exit path later decides on
    /// and cancels any pending refill (the incarnation didn't prove healthy).
    func handleStatusEvents(
        _ events: [AmxStatusEvent], recoveryExpectationToken: UUID? = nil
    ) {
        // A latched-error pane must be inert to further status events. A stray
        // or late `attached` line on the status file must not silently un-error
        // the pane (clearing agent chrome + falsely announcing a fresh shell)
        // while the user is looking at an error state. The latch is only cleared
        // on the legitimate recovery path (decideExitFromStatus on
        // .respawnFresh/.reconnect, or the async legacy probe) — which runs before
        // any new status events can arrive on a recycled pane.
        guard shouldProcessCommandBridgeStatusEvents(errorLatched: errorLatched) else {
            return
        }
        for event in events {
            guard let sessionID, event.session == sessionID.rawValue else { continue }
            switch event.kind {
            case let .attached(created, daemonPid, daemonCreatedAt):
                if let recoveryExpectationToken {
                    guard
                        SessionRecoveryConfirmationCenter.shared.confirm(
                            sessionID,
                            expectationToken: recoveryExpectationToken,
                            daemonPID: daemonPid,
                            createdEpoch: daemonCreatedAt
                        )
                    else {
                        markError(clearBackendMetadata: false)
                        return
                    }
                }
                sessionStore.updateTerminalBackendMetadata(
                    sessionID: hostSessionID,
                    paneID: paneID,
                    metadata: host.pane.executionPlan.remoteOwnedExecution == nil
                        ? AmxBackend.establishedSessionMetadata : .amxRemoteCarrier
                )
                if !created {
                    checkRetainedDaemonMode(sessionID: sessionID, pid: daemonPid, createdAt: daemonCreatedAt)
                }
                if host.pane.executionPlan.remoteOwnedExecution != nil {
                    // A new carrier can rejoin an unchanged remote shell. Its
                    // creation proves neither a fresh shell nor successful SSH.
                    confirmRemoteOwnedAttach()
                    continue
                }
                let incarnation = AmxDaemonIncarnation(pid: daemonPid, createdAt: daemonCreatedAt)
                let outcome = respawnLedger.recordAttach(incarnation)
                // `created` on a first attach means amx launched a new daemon
                // (prior one gone), so any restored `.waiting` is dead. Safe
                // versus a live reattach: `created` == brand-new session, no
                // running agent.
                let didPresentRestart =
                    outcome == .fresh
                    || (created && outcome == .firstAttach && recoveryRecord?.hadEstablishedSessionAtFirstAttach == true)
                // Record the exact target transition caused by clearing restored agent chrome.
                let targetBeforeReset = created && outcome == .firstAttach && !daemonAttachWaiters.isEmpty ? localAPIPane() : nil
                if didPresentRestart {
                    GhosttySurfaceNSView.terminalDiagnosticsLogger.notice(
                        "persistent-session recreated pane=\(self.paneID.uuidString, privacy: .public) outcome=\(String(describing: outcome), privacy: .public) created=\(created, privacy: .public) saved=\(self.recoveryRecord?.hadEstablishedSessionAtFirstAttach == true, privacy: .public)"
                    )
                }
                if outcome == .fresh || didPresentRestart {
                    onFreshDaemonIncarnation(presentRestartNotice: didPresentRestart)
                } else if outcome == .firstAttach && created {
                    sessionStore.resetPaneAgentChromeToShell(
                        sessionID: hostSessionID,
                        paneID: paneID
                    )
                }
                // Arm an uptime-gated budget refill, but NOT on a `.reconnect`.
                // A reconnect re-attaches to the SAME live daemon and spends no
                // budget; rescheduling here would cancel a still-pending refill
                // clock armed for a prior `.fresh` incarnation (the scheduler
                // cancels the existing work item first), so that fresh daemon —
                // if it then crashes — never got its budget refilled. Only a
                // fresh (or first) attach starts a new grace window. We still do
                // NOT refill on attach alone — a crash-looping daemon attaches on
                // every respawn, so an attach-time reset would make the `.error`
                // cap unreachable. The refill fires only if this incarnation
                // survives the grace window; a `session-end` before then cancels
                // it, keeping the budget draining toward `.error`.
                if outcome != .reconnect {
                    scheduleBudgetRefill()
                }
                let targetChange = targetBeforeReset.flatMap { before in localAPIPane().map { (before, $0) } }
                finishDaemonAttachWaits(targetChange: targetChange)

                // Confirm a pending manual remote reconnect. The
                // `attached` event is the same recovery signal the heal path
                // already trusts, so we key off it for all outcomes. On the
                // first attach after `beginManualReconnect` this nils the
                // overlay state and un-sticks a bridge-death `.error` — a
                // same-incarnation `.reconnect` never routes through
                // `resetPaneAgentChromeToShell`, so without this the sidebar
                // would stay `.error` forever after a successful reconnect. It
                // no-ops (returns false) for every ordinary attach, so this is
                // inert outside a reconnect.
                //
                // Read the reconnect payload BEFORE confirm clears it, so the
                // recovery announcement names the host that was actually dialed
                // rather than whatever the live group target resolves to now —
                // the group can move mid-handshake. Skip the
                // announcement when a fresh-shell notice already announced
                // this same event: one announcement per
                // event.
                let reconnectState = sessionStore.session(id: hostSessionID)?
                    .layout.pane(id: paneID)?.remoteReconnect
                if sessionStore.confirmPaneRemoteReconnected(
                    sessionID: hostSessionID,
                    paneID: paneID
                ), !didPresentRestart {
                    let reconnectedHost = reconnectState.flatMap {
                        $0.context.dialedLocalRestart ? nil : $0.context.target.host
                    }
                    announceRemoteReconnected(
                        reconnectedHost,
                        TerminalAccessibilityAnnouncer.paneDescriptor(
                            for: paneID,
                            in: sessionStore.session(id: hostSessionID)
                        )
                    )
                }
            case let .sessionEnd(reason, code):
                // The incarnation that just ended did not clear the grace window,
                // so cancel its pending refill.
                budgetRefillWorkItem?.cancel()
                budgetRefillWorkItem = nil
                latestSessionEndReason = reason
                latestSessionEndCode = code

                // Drive the exit decision NOW from this authoritative signal,
                // rather than waiting for libghostty's process-exit callback.
                // The bridge command sets `wait_after_command`, so on the attach
                // client's exit libghostty parks the surface at "Process exited.
                // Press any key to close" and does NOT deliver a prompt
                // process-exit — so a runtime daemon-death respawn driven off
                // that callback never fires (the pane just sits there). The
                // status-channel session-end is the reliable runtime signal; act
                // on it. `beginExitSupervision` disposes the surface first, so
                // the pane is recreated before the "press any key" screen is ever
                // shown. Guarded against double-drive by the in-flight /
                // resolution flags — a later process-exit (e.g. on a keypress, or
                // once libghostty does fire it) no-ops via the same guards in
                // `handleProcessExit`. exitCode is nil because the armed watcher
                // makes the status path authoritative (it's read before the
                // exitCode branch in supervision).
                if !exitProbeInFlight,
                    !exitResolutionPending,
                    statusWatcher?.isArmed == true
                {
                    beginExitSupervision(exitCode: nil)
                }
            }
        }
    }

    func attachMode(for pane: TerminalPane) -> AmxAttachMode {
        guard pane.terminalBackendMetadata.amxAttachDisposition == .createOrAttach else {
            return .existingOnly
        }
        for group in sessionStore.groups {
            guard let session = group.sessions.first(where: { $0.id == hostSessionID }) else {
                continue
            }
            return .createOrAttach(
                metadata: DaemonRecoveryMetadata(
                    workspaceTitle: session.title,
                    paneTitle: pane.title,
                    groupID: group.id,
                    groupName: group.name,
                    groupRemote: group.remote,
                    agentKind: pane.agentKind
                ))
        }
        return .createOrAttach(
            metadata: DaemonRecoveryMetadata(
                workspaceTitle: nil,
                paneTitle: pane.title,
                groupID: nil,
                groupName: nil,
                groupRemote: nil,
                agentKind: pane.agentKind
            ))
    }

    /// Schedule the grace-gated respawn-budget refill. Replaces any prior pending
    /// refill so only the latest incarnation's window is live. On fire, refills
    /// the budget — the session has now survived long enough to count as
    /// recovered rather than mid-crash-loop.
    private func scheduleBudgetRefill() {
        budgetRefillWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.budgetRefillWorkItem = nil
                self.respawnLedger.refillBudget()
            }
        }
        budgetRefillWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.budgetRefillGrace,
            execute: workItem
        )
    }

    private func checkRetainedDaemonMode(sessionID: TerminalSessionID, pid: Int, createdAt: Int) {
        guard let pid = pid_t(exactly: pid), pid > 0, let statusChannel else { return }
        let paneID = paneID
        let socketPath = AmxBackend.sessionSocketDirectory() + "/" + sessionID.rawValue
        Task { [weak self] in
            let managed = await Task.detached(priority: .utility) {
                try? LocalAmxConnection.managedMode(socketPath: socketPath, pid: pid, createdAt: createdAt)
            }.value
            guard managed == false, let self, self.statusChannel == statusChannel,
                self.sessionID == sessionID, self.paneID == paneID, !self.errorLatched,
                self.statusWatcher != nil
            else { return }
            self.runtime.restartedSessionNotices[paneID] = .init(kind: .unmanaged)
        }
    }

    /// Hook fired when an `attached` event reports a daemon incarnation distinct
    /// from the last one seen — i.e. the session was respawned, not reconnected.
    ///
    /// Clears stale agent chrome on the pane so a respawned shell does not inherit
    /// the dead incarnation's agent identity (kind, execution state, attention).
    /// Also handles first attach when a saved pane's session was recreated.
    /// Reconnects to a live daemon preserve chrome for an ongoing agent run.
    func onFreshDaemonIncarnation(presentRestartNotice: Bool = true) {
        guard runtime.isCommandBridgeEnabled else {
            return
        }
        sessionStore.resetPaneAgentChromeToShell(sessionID: hostSessionID, paneID: paneID)
        guard presentRestartNotice else { return }
        runtime.restartedSessionNotices[paneID] = .init(kind: .freshShell)
        let session = sessionStore.session(id: hostSessionID)
        announceSessionRespawnedFresh(
            session?.title ?? host.pane.title,
            TerminalAccessibilityAnnouncer.paneDescriptor(for: paneID, in: session)
        )
    }

}
