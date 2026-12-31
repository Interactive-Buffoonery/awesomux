import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit
import OSLog

extension GhosttySurfaceNSView {
    func enqueueTerminalAttentionEvent(_ operation: @escaping @MainActor (GhosttySurfaceNSView) -> Void) {
        let revision = terminalEventState.bindingRevision
        let surfaceIdentity = currentMouseSurfaceIdentity
        let sessionID = sessionID
        let paneID = paneID
        let terminalSessionID = pane.terminalSessionID
        let executionPlan = pane.executionPlan
        terminalEventState.enqueueTerminalAttentionEvent { [weak self] in
            guard let self,
                terminalEventState.bindingRevision == revision,
                self.sessionID == sessionID, self.paneID == paneID,
                pane.terminalSessionID == terminalSessionID, pane.executionPlan == executionPlan,
                currentMouseSurfaceIdentity == surfaceIdentity,
                let livePane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
                livePane.terminalSessionID == terminalSessionID, livePane.executionPlan == executionPlan
            else { return }
            operation(self)
        }
    }

    func markNeedsAttention(
        reason: AttentionReason = .bell,
        observedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
        wasBackground: Bool = true
    ) {
        sessionStore.recordOutputNotification(
            sessionID: sessionID, paneID: paneID, reason: reason, observedAt: observedAt,
            canNotify: wasBackground
                && Self.shouldMarkGenericOutputNeedsAttention(
                    isKeyWindow: window?.isKeyWindow == true,
                    isSelectedWorkspace: sessionStore.selectedSessionID == sessionID)
        )
    }

    nonisolated static func shouldMarkGenericOutputNeedsAttention(
        isKeyWindow: Bool,
        isSelectedWorkspace: Bool
    ) -> Bool {
        !(isKeyWindow && isSelectedWorkspace)
    }

    func handleCommandFinished(
        exitCode: Int16,
        durationNanoseconds: UInt64 = 0,
        finishedAt: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) {
        guard !pane.isBrowser else { return }
        if let completion = ShellCommandCompletion(exitCode: exitCode, durationNanoseconds: durationNanoseconds) {
            sessionStore.recordCommandCompletion(
                sessionID: sessionID, paneID: paneID, terminalSessionID: pane.terminalSessionID, executionPlan: pane.executionPlan,
                completion: completion, at: Date(timeIntervalSinceReferenceDate: finishedAt)
            )
        }
        // Cache the exit code for `closeAfterProcessExit` to consult. This event
        // fires after every shell command, so process-exit supervision must wait
        // for libghostty's separate close callback.
        commandExitCache.record(
            exitCode: exitCode,
            at: finishedAt
        )
        refreshSSHAfterCommand()

        let isShellSession = isShellPane
        if isShellSession {
            shellCommandFinishedIdleLatched = true
        }
        runtime.refreshShellActivity(in: sessionStore)
        if isShellSession {
            runtime.scheduleShellActivityRefreshAfterCommandFinished(for: paneID, in: sessionStore)
        }

        // A successful command in a pane whose execution state is `.error`
        // clears the stale indicator. Gated on execution state so attention's
        // `.needsAttention` display projection does not hide a stale error.
        // Drop the event entirely if the session was removed between the
        // libghostty callback and this read.
        guard let liveSession = sessionStore.session(id: sessionID) else {
            return
        }
        let livePane = liveSession.layout.pane(id: paneID)
        let liveExecutionState = livePane?.agentExecutionState ?? .idle
        let liveAgentKind = livePane?.agentKind ?? .shell
        let detectorResult = terminalEventState.agentOutputDetector.stateForCommandFinished(
            exitCode: exitCode,
            agentWasActive: terminalEventState.hasObservedAgentActivity,
            liveAgentKind: liveAgentKind
        )
        switch terminalEventState.handleCommandFinishedReducer.decision(
            liveExecutionState: liveExecutionState,
            exitCode: exitCode,
            detectorResult: detectorResult,
            liveAgentKind: liveAgentKind
        ) {
        case .clearStaleError:
            handleStaleErrorCleared()
        case .applyDetectedState(let detectedState):
            applyDetectedAgentState(detectedState)
        case .noop:
            break
        }
    }

    private func refreshSSHAfterCommand() {
        let foregroundProcess = foregroundProcessLivenessAndSample(includeLibprocSample: true)
        let observedPane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)
        let foregroundCommand =
            if commandBridgeSessionID != nil {
                commandBridgeEnactor.foregroundComm()
            } else {
                foregroundProcess.sample?.comm
            }
        let justObservedSSHClient = sessionStore.clearManagedSSHObservationIfExitedToLocalShell(
            sessionID: sessionID,
            paneID: paneID,
            liveness: foregroundProcess.liveness,
            foregroundCommand: foregroundCommand,
            localShellOwnsTerminal: observedPane.map {
                $0.hasObservedManagedSSH || $0.hasObservedPendingRemoteSSHProcess
            } == true
                && localShellOwnsTerminal(sample: foregroundProcess.sample)
        )
        resetAgentChromeIfEnteringSSH(justObservedSSHClient: justObservedSSHClient)
    }
    /// `amx attach` re-sends its size on SIGWINCH. The daemon counts that as
    /// the pane the user last looked at when choosing the next leader.
    @MainActor
    func nudgeAmxAttachAttention() {
        guard NSApp.isActive, window?.isKeyWindow == true, commandBridgeSessionID != nil, let surface,
            !ghostty_surface_process_exited(surface),
            let processGroup = pid_t(exactly: ghostty_surface_foreground_pid(surface)), processGroup > 0
        else { return }
        killpg(processGroup, SIGWINCH)
    }

    /// Side effects for the `.clearStaleError` decision: drop the red error
    /// indicator and announce the change to assistive technology. Centralized
    /// so any future `.error → .idle` follow-up has a single edit site.
    func handleStaleErrorCleared() {
        clearStaleErrorState()
        TerminalAccessibilityAnnouncer.announceErrorCleared()
    }

    /// Drop the cached exit code and the store's sticky `.error` flag together.
    /// Called from every path that transitions a session OUT of `.error` —
    /// otherwise a stale non-zero cached exit code from this morning's
    /// failed build can resurrect the red paint when a later close fires
    /// without its own `command_finished` (login wrappers, surfaces that lose
    /// shell integration mid-session).
    func clearStaleErrorState() {
        commandExitCache.clear()
        sessionStore.clearStaleErrorIfPresent(id: sessionID, paneID: paneID)
    }

}
