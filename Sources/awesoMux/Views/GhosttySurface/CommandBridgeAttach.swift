import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import OSLog
import UnicodeHygiene

extension CommandBridgeEnactor {
    // MARK: - Attach / local-shell fork

    /// Decide what a surface creation should spawn and, on `.bridgeAttach`, mint
    /// the status channel, arm the watcher, and record the bridge session.
    /// Returns the launch the host passes to `runtime.createSurface`. Called
    /// from `createSurfaceIfNeeded`.
    func prepareAttach(for pane: TerminalPane, bridgeEnabled: Bool) -> SurfaceLaunchCommand {
        discardRemoteOwnedExitStatusFile()
        let remote = pane.executionPlan.remoteTarget
        let mode = attachMode(for: pane)
        // Probe before minting a status file. Remote-owned carriers ignore
        // the command-bridge toggle and never use the managed bridge command.
        func attachCommand(status: AmxStatusChannel?) -> String? {
            if let execution = pane.executionPlan.remoteOwnedExecution {
                return remoteOwnedCarrierCommandProvider(pane.terminalSessionID, status, execution, mode)
            }
            return bridgeEnabled ? attachCommandProvider(pane.terminalSessionID, status, remote, mode) : nil
        }
        let baseAttachCommand = attachCommand(status: nil)
        let policyResult = BridgeSurfaceCommandPolicy.command(
            bridgeEnabled: bridgeEnabled,
            attachCommandAvailable: baseAttachCommand != nil,
            executionPlan: pane.executionPlan
        )
        switch policyResult {
        case .bridgeAttach:
            // The policy gated this arm on availability, so this is non-nil.
            guard let baseAttachCommand else { return .localShell }
            // No pre-attach existence check: `amx attach` recreates a dead
            // daemon (zmx ensureSession), so an established-but-dead session
            // respawns a fresh shell silently instead of latching to blank.
            // A live daemon reconnects with full scrollback.
            sessionID = pane.terminalSessionID
            // Capture before surface creation stamps the current spawn metadata.
            if recoveryRecord?.hadEstablishedSessionAtFirstAttach == nil {
                recoveryRecord?.hadEstablishedSessionAtFirstAttach =
                    pane.terminalBackendMetadata == AmxBackend.establishedSessionMetadata
            }
            // A fresh channel per surface creation guarantees a respawn never
            // reads a stale feed. `makeStatusChannel` is optional: a failed
            // secure pre-create (file squat, EACCES) returns nil, in which case
            // we attach WITHOUT `AMX_STATUS_FILE`/`AMX_STATUS_TOKEN` and the
            // exit handler degrades to its legacy exitCode + `amx list` probe.
            let channel = statusChannelProvider(pane.terminalSessionID)
            // Arm only once the command is known to CARRY the channel. Arming
            // first would leave a watcher sitting on a file the spawned command
            // never names, so `beginExitSupervision` would trust an empty feed
            // instead of falling back to the legacy exitCode probe.
            if let channel,
                let command = attachCommand(status: channel)
            {
                return beginAttachWatch(for: pane, mode: mode, channel: channel, command: command)
            }
            // No usable channel: drop any file we just minted (nothing will ever
            // write it) and clear the stale watcher. Ordinary attach keeps its
            // legacy statusless fallback; recovery fails closed below.
            if let channel {
                try? FileManager.default.removeItem(at: channel.fileURL)
            }
            beginStatusWatch(channel: nil)
            return prepareStatuslessAttach(for: pane, baseAttachCommand: baseAttachCommand)
        case .remoteOwnedAttach:
            // A pane re-pointed from a bridge session to a remote-owned one
            // reaches here with the previous attach's watcher still armed on a
            // feed the far host writes nothing to. Drop it before anything else
            // rather than relying on `handleSessionRepoint` having run first.
            beginStatusWatch(channel: nil)
            return prepareStatuslessAttach(for: pane)
        case .remoteUnavailable:
            // A remote-tagged group whose attach command couldn't be built —
            // bundled `amx` missing, OR the command bridge globally disabled —
            // must never fall through to a local shell: the user could type
            // secrets into what looks like the remote host but is actually
            // their own machine. Surface a visible error latch instead.
            latchErrorDeferringChrome()
            return .localShell
        case .localShell:
            // Non-remote panes only (a remote group routes to
            // `.remoteUnavailable`/`.remoteOwnedAttach` above whether or not the
            // bridge is on). Two sub-cases land here: (a) the bridge is disabled
            // — already cleared by the pre-guard in `createSurfaceIfNeeded`; or
            // (b) the bridge is on but no attach command could be built (bundled
            // `amx` missing). Only (b) is worth a diagnostic, which the host emits.
            clearStateForLocalShellFallback()
            return .localShell
        }
    }

    private func prepareStatuslessAttach(
        for pane: TerminalPane, baseAttachCommand: String? = nil
    ) -> SurfaceLaunchCommand {
        if attachMode(for: pane) == .existingOnly {
            SessionRecoveryConfirmationCenter.shared.cancel(pane.terminalSessionID)
            latchErrorDeferringChrome(clearBackendMetadata: false)
            return .localShell
        }
        if pane.executionPlan.remoteOwnedExecution == nil, let baseAttachCommand {
            return .bridgeAttach(baseAttachCommand)
        }
        guard let execution = pane.executionPlan.remoteOwnedExecution,
            let sessionName = execution.sessionName
        else {
            // `SSHExecution`'s failable init and its decode-time re-check
            // make a nameless `.remoteZmx` plan unrepresentable, so this is
            // dead today — but a nameless remote pane has nothing to attach
            // to, and ADR-0022 says such a pane errors rather than falls
            // through to a typable local shell. Fail safe, don't trap.
            latchErrorDeferringChrome()
            return .localShell
        }
        // REQUIRED: `handleProcessExit` returns early (letting the host
        // silently close the pane) unless a session id is recorded, so
        // without this a dropped ssh would vanish instead of latching.
        sessionID = pane.terminalSessionID
        // Mint a fresh status file per attach. A failure to mint is not
        // worth refusing the attach over — the pane still connects, it just
        // loses the ability to tell a clean `exit` from a dropped
        // connection, which is exactly the behaviour it had before.
        remoteOwnedExitStatusFile = remoteOwnedExitStatusFileProvider(pane.terminalSessionID)
        return .remoteOwnedAttach(
            remoteOwnedAttachCommandProvider(
                execution.target,
                sessionName,
                remoteOwnedExitStatusFile
            )
        )
    }

    /// Latch synchronously so `createSurfaceIfNeeded`'s post-return guard blocks
    /// the local-shell fallthrough (ADR-0022 trust boundary — a remote-tagged
    /// pane must never spawn a typable LOCAL shell). But DEFER `markError`'s
    /// @Observable store writes: `prepareAttach` runs inside
    /// `createSurfaceIfNeeded`, which runs inside SwiftUI's layout pass. Mutating
    /// observed state there re-enters the sidebar hosting controller's `rootView`
    /// update mid-layout and trips AppKit's "more Update Constraints passes than
    /// views" runaway guard — an uncaught NSException that beachballs then kills
    /// the app. One runloop hop lands the error chrome in a fresh, non-reentrant
    /// layout pass.
    private func latchErrorDeferringChrome(clearBackendMetadata: Bool = true) {
        errorLatched = true
        finishDaemonAttachWaits()
        DispatchQueue.main.async { [weak self] in
            self?.markError(clearBackendMetadata: clearBackendMetadata)
        }
    }

    /// Retire a pending manual reconnect's overlay on a remote-owned pane. That
    /// pane never sees an `attached` status event — the far host's zmx reports
    /// into no local side channel — so a successful spawn is the only signal
    /// there is, and without this the disconnected/reconnecting overlay would
    /// stay painted forever after a successful reconnect. Optimistic by
    /// construction: an ssh that dies a moment later re-latches through
    /// `markError`, which re-arms the overlay. No-ops for every ordinary spawn.
    ///
    /// The announcement must NOT be. A spawned local ssh child is evidence that
    /// a process started, not that the attach landed: an unreachable host, a
    /// pending authentication prompt, or a missing remote `zmx` each spawn just
    /// as successfully, and "Reconnected to <host>" told a VoiceOver user the
    /// session was back when it was not. Gating the speech on real attach
    /// evidence isn't available here — the only channel to the far host is the
    /// interactive ssh itself, and probing it would block on a password or
    /// passphrase prompt — so the announcement names the attempt instead. The
    /// outcome keeps its own voice either way: a failure re-latches and the
    /// disconnected overlay announces the failure (its `lastAnnouncementID`
    /// clears on `.reconnecting`, so a re-latch on the same host speaks again).
    func confirmRemoteOwnedAttach() {
        // Read the payload BEFORE confirm clears it so the announcement names
        // the host that was actually dialed (same ordering as the `attached`
        // path in `handleStatusEvents`).
        let reconnectState = sessionStore.session(id: hostSessionID)?
            .layout.pane(id: paneID)?.remoteReconnect
        guard
            sessionStore.confirmPaneRemoteReconnected(
                sessionID: hostSessionID,
                paneID: paneID
            )
        else {
            return
        }
        announceRemoteReconnectStarted(
            reconnectState.flatMap {
                $0.context.dialedLocalRestart ? nil : $0.context.target.host
            },
            TerminalAccessibilityAnnouncer.paneDescriptor(
                for: paneID,
                in: sessionStore.session(id: hostSessionID)
            )
        )
    }

    /// The observed foreground process name itself, for callers that match
    /// against patterns rather than one exact executable (the document-nudge
    /// prompt gate). Nil means no usable evidence, which every consumer
    /// must treat as deny.
    /// Log which guard denied access so failures can be diagnosed in the field.
    func foregroundComm(
        probe: (pid_t) -> String? = {
            ProcessLivenessProbe.terminalForegroundComm(daemonPID: $0)
        }
    ) -> String? {
        guard sessionID != nil else {
            Self.nudgeGateLogger.info(
                "nudge probe: pane \(self.paneID.uuidString, privacy: .public) has no bridge session (plain local shell or bridge disabled)"
            )
            return nil
        }
        guard !errorLatched else {
            Self.nudgeGateLogger.info(
                "nudge probe: pane \(self.paneID.uuidString, privacy: .public) is error-latched")
            return nil
        }
        guard let rawPID = respawnLedger.lastIncarnation?.pid,
            let daemonPID = pid_t(exactly: rawPID)
        else {
            Self.nudgeGateLogger.info(
                "nudge probe: pane \(self.paneID.uuidString, privacy: .public) has no daemon incarnation (status channel silent - stale bundled amx?)"
            )
            return nil
        }
        return probe(daemonPID)
    }

    /// Field diagnostics for the document-nudge evidence chain.
    nonisolated private static let nudgeGateLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "DocumentNudgeGate"
    )

    /// Break this pane's live bridge generation:
    /// cancel the reverse forward, `rm` the remote socket by exact ledger path,
    /// shut the listener/supervisor/coordinator, and retire the per-session
    /// preflight. Fire-and-forget (teardown is async best-effort) and idempotent
    /// (the registry no-ops an unknown session). This mirrors the genuine-close
    /// teardown the `discardSurface` hook already runs; the three callers here —
    /// local-shell fallback, session re-point, error latch — are the other
    /// lifecycle events that end a bridge generation WITHOUT going through that
    /// hook. A heal/respawn deliberately does NOT call this: the generation is
    /// transferred and the attach breaks the old one only after the
    /// successor publishes (the recovery-record survival contract).
    func tearDownBridgeGeneration(for session: TerminalSessionID?) {
        guard let session else { return }
        runtime.retireBridgeAttachPreflightAndGeneration(for: session)
    }

    func clearStateForLocalShellFallback() {
        cancelCleanExitWatchDrain()
        runtime.clearSessionRestartNotice(for: paneID, afterLayout: true)
        let recoverySessionID =
            recoveryRecord?.terminalSessionID
            ?? sessionID
        tearDownBridgeGeneration(for: recoverySessionID)
        // A pane falling back from a bridge session to a local shell must not
        // inherit the dead bridge session's OSC 9;4 progress — the old view's
        // expiry timer died with it, so nothing else would ever clear it.
        // Gated on having actually been bridged: this method also
        // runs on every `createSurfaceIfNeeded` for plain local panes (before
        // the `surface == nil` guard), where clearing would stomp live
        // progress from the running shell.
        if recoverySessionID != nil {
            sessionStore.updatePane(
                sessionID: hostSessionID,
                paneID: paneID,
                progressReport: TerminalProgressReport(state: .remove)
            )
        }
        sessionID = nil
        errorLatched = false
        exitResolutionPending = false
        exitProbeInFlight = false
        // Clear the established-bridge metadata so the Path Bar's cwd poll stops
        // keying this pane as a live bridge pane: after a fallback to local
        // shell the bridge session is gone, but the poll would otherwise keep
        // querying its dead id every ~4s. A later bridge re-attach re-writes
        // `established`. `updateTerminalBackendMetadata` no-ops when already empty.
        sessionStore.updateTerminalBackendMetadata(
            sessionID: hostSessionID,
            paneID: paneID,
            metadata: .empty
        )
        // The status feed and respawn budget are bridge-only. Tearing them down
        // here covers both callers: the bridge-disabled local-shell fallback and
        // the `.markExited` clean-exit route. `stop()` is idempotent.
        statusWatcher?.stop()
        statusWatcher = nil
        statusChannel = nil
        latestSessionEndReason = nil
        latestSessionEndCode = nil
        budgetRefillWorkItem?.cancel()
        budgetRefillWorkItem = nil
        if let recoverySessionID {
            runtime.discardCommandBridgeRecoveryRecord(for: recoverySessionID)
        }
    }

    private func beginAttachWatch(for pane: TerminalPane, mode: AmxAttachMode, channel: AmxStatusChannel, command: String)
        -> SurfaceLaunchCommand
    {
        let recoveryExpectationToken =
            mode == .existingOnly
            ? SessionRecoveryConfirmationCenter.shared.expectationToken(
                for: pane.terminalSessionID
            ) : nil
        guard mode != .existingOnly || recoveryExpectationToken != nil else {
            try? FileManager.default.removeItem(at: channel.fileURL)
            beginStatusWatch(channel: nil)
            latchErrorDeferringChrome(clearBackendMetadata: false)
            return .localShell
        }
        beginStatusWatch(
            channel: channel, recoveryExpectationToken: recoveryExpectationToken
        )
        return .bridgeAttach(command)
    }
}
