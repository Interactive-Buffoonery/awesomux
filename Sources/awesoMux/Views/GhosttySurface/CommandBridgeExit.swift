import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import OSLog
import UnicodeHygiene

extension CommandBridgeEnactor {
    // MARK: - Exit supervision

    func beginExitSupervision(exitCode: Int16?) {
        exitResolutionPending = false
        guard let sessionID,
            !exitProbeInFlight
        else {
            return
        }

        exitProbeInFlight = true
        host.commandExitCache.clear()

        // Snapshot whether the status feed was armed BEFORE disposing the surface:
        // `disposeNativeSurface()` calls `statusWatcher?.stop()`, which flips
        // `isArmed` to false. Reading it after dispose would make the status-driven
        // branch unreachable and send every exit through the legacy `exitCode` /
        // `amx list` path instead of the authoritative session-end reason.
        let statusFeedWasArmed = statusWatcher?.isArmed == true
        if statusFeedWasArmed, latestSessionEndReason == nil {
            statusWatcher?.drainPendingEvents()
        }

        if statusFeedWasArmed, latestSessionEndReason == .shellExit, latestSessionEndCode == 0,
            host.pane.executionPlan == .local, !localAPIWatches.isEmpty
        {
            // zmx sends SessionEnd to both attaches. Keep the surface alive
            // briefly so the watch can commit its remaining frames with the
            // normal grant and target checks before we remove the pane.
            let drain = DispatchWorkItem { [weak self] in self?.finishCleanExitWatchDrain() }
            cleanExitWatchDrain = drain
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1), execute: drain)
            return
        }
        completeExitSupervision(sessionID: sessionID, exitCode: exitCode, statusFeedWasArmed: statusFeedWasArmed)
    }

    func completeExitSupervision(sessionID: TerminalSessionID, exitCode: Int16?, statusFeedWasArmed: Bool) {
        // This is deliberately a superset of the remote-owned failure branch:
        // existing-only rejection and clean exit discard the temporary capture.
        let capturesRemoteOutput = host.pane.executionPlan.remoteOwnedExecution != nil
        let diagnosticText = capturesRemoteOutput ? Self.remoteFailureTail(host.visibleTerminalText()) : nil
        if host.hasNativeSurface {
            host.disposeNativeSurface(resetHostedLayer: true)
        }

        // Patched-protocol path: a status watcher actually ARMED, so the attach
        // client's `session-end` reason (or its absence) is authoritative.
        // Decide synchronously via the pure policy — no `amx list` probe needed.
        // Gate on the watcher having been armed, not merely on a non-nil channel:
        // if arming silently failed (missing/unvalidatable file) the feed never
        // delivers, so a non-nil-channel-only gate would mis-decide off an empty
        // feed. The legacy exitCode + `sessionExists` path below is the fallback
        // for an unpatched amx / missing status file / failed arm.
        if statusFeedWasArmed {
            decideExitFromStatus(diagnosticText: diagnosticText)
            return
        }

        if sessionStore.session(id: hostSessionID)?.layout.pane(id: paneID)?
            .terminalBackendMetadata.amxAttachDisposition == .existingOnly
        {
            SessionRecoveryConfirmationCenter.shared.cancel(sessionID)
            markError(clearBackendMetadata: false)
            return
        }

        // Direct SSH (or a carrier whose status feed failed) never enters
        // local-shell fallback or automatic reattach. Only the direct launch
        // writes the exit file; missing evidence fails closed.
        // The status comes from the attach wrapper's own file, NOT the passed
        // `exitCode`: that argument carries libghostty's `command_finished`
        // cache, which holds whatever OSC 133 the pane last saw — including
        // ones the far host's own shell integration emitted — with no
        // correlation to this attach. `AmxBackend.consumeRemoteOwnedExitStatus`
        // reads a file only this attach's wrapper writes. ssh forwards the
        // remote shell's own status and reserves 255 for its transport
        // failures, so a 0 is a deliberate `exit` (close the pane exactly like a
        // local shell) and anything else, including a missing file, is
        // a failure worth surfacing.
        if host.pane.executionPlan.remoteOwnedExecution != nil {
            let status = remoteOwnedExitStatusFile.flatMap(remoteOwnedExitStatusConsumer)
            remoteOwnedExitStatusFile = nil
            if status == 0 {
                // Clear BEFORE closing — the recursion floor in
                // `handleProcessExit` (see the `.markExited` arm).
                clearStateForLocalShellFallback()
                host.closeAfterProcessExit(processAlive: false)
            } else {
                // Clears the in-flight flag itself, and (remoteTarget being
                // non-nil) latches `remoteReconnect = .disconnected` for the
                // reconnect overlay.
                markError(diagnosticText: diagnosticText)
            }
            return
        }

        guard exitCode == 0 else {
            exitProbeInFlight = false
            markError()
            return
        }

        probeLegacySession(sessionID)
    }
    private func probeLegacySession(_ sessionID: TerminalSessionID) {
        let hostSessionID = hostSessionID
        let paneID = paneID
        legacyExitProbeGeneration &+= 1
        let probeGeneration = legacyExitProbeGeneration
        let sessionExistsProvider = sessionExistsProvider
        Task { @MainActor [weak self, hostSessionID, paneID, sessionID, probeGeneration, sessionExistsProvider] in
            let sessionExists = await sessionExistsProvider(sessionID)
            guard let self, self.legacyExitProbeGeneration == probeGeneration else {
                return
            }
            guard self.hostSessionID == hostSessionID,
                self.paneID == paneID,
                self.sessionID == sessionID
            else {
                self.exitProbeInFlight = false
                return
            }

            self.exitProbeInFlight = false
            guard let currentPane = self.sessionStore.session(id: hostSessionID)?.layout.pane(id: paneID),
                currentPane.terminalSessionID == sessionID
            else {
                return
            }

            guard self.runtime.isCommandBridgeEnabled else {
                self.clearStateForLocalShellFallback()
                self.host.scheduleSurfaceCreationIfNeeded()
                return
            }

            guard sessionExists else {
                self.markError()
                return
            }

            self.errorLatched = false
            self.host.shellCommandFinishedIdleLatched = false
            guard
                let recovery = self.sessionStore.healCommandBridgePaneInPlace(
                    sessionID: hostSessionID,
                    paneID: paneID,
                    metadata: AmxBackend.establishedSessionMetadata
                )
            else {
                return
            }
            self.host.pane = recovery.pane
            self.host.paneID = recovery.paneID
            self.sessionID = recovery.terminalSessionID
            self.host.remountFreshSurfaceAfterCommandBridgeHeal(recovery)
        }
    }

    /// Status-driven exit decision: map the latest `session-end` reason (or its
    /// absence) through the pure `BridgeSessionEndPolicy`, then enact the result.
    /// Synchronous — the reason is already known, no async daemon probe needed.
    func decideExitFromStatus(diagnosticText: String? = nil) {
        if let sessionID,
            sessionStore.session(id: hostSessionID)?.layout.pane(id: paneID)?
                .terminalBackendMetadata.amxAttachDisposition == .existingOnly
        {
            latestSessionEndReason = nil
            latestSessionEndCode = nil
            SessionRecoveryConfirmationCenter.shared.cancel(sessionID)
            markError(clearBackendMetadata: false)
            return
        }
        let reason = latestSessionEndReason
        let exitCode = latestSessionEndCode
        let isRemote = host.pane.executionPlan.remoteTarget != nil
        let command: BridgeSessionEndCommand
        if host.pane.executionPlan.remoteOwnedExecution != nil {
            // Carrier failure must never respawn SSH or a local shell. Only
            // the authenticated ssh clean-exit signal closes this pane.
            command = reason == .shellExit && exitCode == 0 ? .markExited : .error
        } else {
            command = BridgeSessionEndPolicy.decide(
                reason: reason,
                bridgeEnabled: runtime.isCommandBridgeEnabled,
                isRemote: isRemote,
                exitCode: exitCode,
                respawnAttempts: respawnLedger.respawnAttempts,
                maxAttempts: Self.maxRespawnAttempts
            )
        }

        // Consume the reason regardless of outcome so a later spurious exit on
        // the same pane can't re-decide off this same stale signal.
        latestSessionEndReason = nil
        latestSessionEndCode = nil

        switch command {
        case .respawnFresh, .reconnect:

            recoverSession(command: command, reason: reason)
        case .markExited:
            // A clean shell exit (or bridge disabled): the session is genuinely
            // over, so route through the SAME path a normal non-bridge clean
            // process exit takes — let the pane close/recycle. Clearing the
            // bridge state first (which nils `sessionID` and the in-flight flag)
            // makes the re-entrant `host.closeAfterProcessExit` call see
            // `handleProcessExit` return false at its `sessionID != nil` guard,
            // so it falls through to the standard recycle/close branch instead of
            // re-entering supervision. This ordering — clear BEFORE close — is the
            // recursion floor; it must not be reordered. See the guard in
            // `handleProcessExit`.
            clearStateForLocalShellFallback()
            host.closeAfterProcessExit(processAlive: false)

        case .error:
            // Respawn budget exhausted — stop trying and surface the failure.
            // `markError` clears the in-flight flag itself.
            markError(diagnosticText: diagnosticText)
        }
    }

    func scheduleCloseResolution() {
        let hostSessionID = hostSessionID
        let paneID = paneID
        exitResolutionPending = true
        Task { @MainActor [weak self, hostSessionID, paneID] in
            try? await ContinuousClock().sleep(for: .milliseconds(100))
            guard let self else {
                return
            }
            guard self.hostSessionID == hostSessionID,
                self.paneID == paneID
            else {
                self.exitResolutionPending = false
                return
            }
            guard self.exitResolutionPending else {
                return
            }
            guard self.sessionID != nil else {
                self.exitResolutionPending = false
                return
            }

            self.beginExitSupervision(exitCode: self.host.commandExitCache.exitCode)
        }
    }

    private func recoverSession(command: BridgeSessionEndCommand, reason: SessionEndReason?) {
        // Both mechanically re-attach: `amx attach` recreates a dead daemon
        // (respawnFresh) or reconnects a live one (reconnect). The only
        // difference is chrome handling on the next `attached` event, which
        // the incarnation hook owns.
        //
        // Count crash recovery, including a missing session-end report.
        // A user detach reconnects to a healthy daemon and must not
        // exhaust the crash budget.
        if command == .respawnFresh {
            respawnLedger.recordRespawnAttempt()
        }
        // Clear the in-flight flag before re-arming: `createSurfaceIfNeeded`
        // guards on `!exitProbeInFlight`, so it must read false for the
        // re-attach to proceed.
        exitProbeInFlight = false
        errorLatched = false
        host.shellCommandFinishedIdleLatched = false
        // A dead daemon's OSC 9;4 progress is definitely stale, and the
        // remounted view would paint it until the fresh incarnation's
        // `attached` event drains through `onFreshDaemonIncarnation`
        // (which owns the reset for ambiguous respawns — a nil/unknown
        // reason may be a same-daemon reconnect whose progress is live).
        // Clear it BEFORE remount so the new surface's first frame is
        // clean.
        if reason == .daemonDied {
            sessionStore.updatePane(
                sessionID: hostSessionID,
                paneID: paneID,
                progressReport: TerminalProgressReport(state: .remove)
            )
        }
        guard let currentPane = sessionStore.session(id: hostSessionID)?.layout.pane(id: paneID),
            let recovery = sessionStore.healCommandBridgePaneInPlace(
                sessionID: hostSessionID,
                paneID: paneID,
                metadata: currentPane.terminalBackendMetadata
            )
        else {
            return
        }
        host.pane = recovery.pane
        host.paneID = recovery.paneID
        sessionID = recovery.terminalSessionID
        host.remountFreshSurfaceAfterCommandBridgeHeal(recovery)

    }
}
