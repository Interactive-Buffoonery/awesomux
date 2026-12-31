import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit
import OSLog

extension GhosttySurfaceNSView {
    @MainActor
    func resetAgentChromeIfEnteringSSH(justObservedSSHClient: Bool) {
        let agentKind =
            sessionStore.session(id: sessionID)?
            .layout.pane(id: paneID)?.agentKind ?? .shell
        guard
            AgentLivenessPolicy.shouldResetAgentChromeOnSSHForegroundObservation(
                agentKind: agentKind,
                justObservedSSHClient: justObservedSSHClient
            )
        else {
            return
        }
        applyAgentRuntimeEvent(
            AgentRuntimeEvent(
                source: .unknown,
                executionState: .idle,
                phase: .sessionEnd
            ))
    }

    /// Refills the bounded libproc probe budget while a pending SSH target
    /// waits for foreground observation. Background sampler ticks can drain the
    /// budget before ssh reaches the foreground; visibility edges and
    /// pending-target identity changes reopen the window.
    @MainActor
    func replenishPendingSSHForegroundProbeBudget() {
        guard let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
            let pendingTarget = pane.pendingRemoteSSHTarget,
            !pane.hasObservedPendingRemoteSSHProcess
        else {
            return
        }
        pendingSSHForegroundProbeTarget = pendingTarget
        remainingSSHForegroundProbes = Self.pendingSSHForegroundProbeLimit
    }

    nonisolated static func updatePendingSSHForegroundProbeBudget(
        pendingTarget: String?,
        hasObservedPendingRemoteSSHProcess: Bool,
        shouldProbe: Bool,
        pendingTargetIdentity: inout String?,
        attemptsRemaining: inout Int,
        limit: Int
    ) {
        let hasUnobservedPendingSSH =
            pendingTarget != nil && !hasObservedPendingRemoteSSHProcess
        if pendingTarget == nil {
            pendingTargetIdentity = nil
            attemptsRemaining = limit
        } else if hasUnobservedPendingSSH {
            if pendingTargetIdentity != pendingTarget {
                pendingTargetIdentity = pendingTarget
                attemptsRemaining = limit
            } else if shouldProbe, attemptsRemaining > 0 {
                attemptsRemaining -= 1
            }
        }
    }

    nonisolated static func shouldProbeForAgentExit(
        agentKind: AgentKind,
        hasManagedSSHObservation: Bool,
        mayProbeManagedSSHObservation: Bool = true,
        hasObservedAgentActivity: Bool,
        shellHasForegroundCommand: Bool
    ) -> Bool {
        agentKind != .shell || (hasManagedSSHObservation && mayProbeManagedSSHObservation)
            || hasObservedAgentActivity
            || shellHasForegroundCommand
    }

    @MainActor
    func shellActivitySnapshot() -> ShellActivitySnapshot? {
        guard isShellPane,
            let isAwayFromPrompt = promptMarkerIsAwayFromPrompt()
        else {
            return nil
        }

        if !isAwayFromPrompt {
            shellCommandFinishedIdleLatched = false
        }

        return ShellActivitySnapshot(
            sessionID: sessionID,
            paneID: paneID,
            isBusy: Self.resolvedShellActivityBusy(
                promptMarkerIsAwayFromPrompt: isAwayFromPrompt,
                commandFinishedIdleLatched: shellCommandFinishedIdleLatched
            )
        )
    }

    static func resolvedShellActivityBusy(
        promptMarkerIsAwayFromPrompt: Bool,
        commandFinishedIdleLatched: Bool
    ) -> Bool {
        commandFinishedIdleLatched ? false : promptMarkerIsAwayFromPrompt
    }

    @MainActor
    func promptMarkerIsAwayFromPrompt() -> Bool? {
        guard let surface else {
            return nil
        }

        let isAwayFromPrompt = ghostty_surface_needs_confirm_quit(surface)
        if !isAwayFromPrompt {
            terminalPromptObserved = true
        }
        return isAwayFromPrompt
    }

    // No `draw(_:)` override: libghostty owns presentation on its renderer
    // thread (vsync-paced CVDisplayLink, `vendor/ghostty/src/renderer/generic.zig`),
    // matching Ghostty.app's `SurfaceView_AppKit`. A synchronous
    // `ghostty_surface_draw` here would add a redundant main-thread present
    // at PTY rate and stall scrolling. Passive shell/agent samplers run from
    // one runtime-owned task.

    func updateTerminalTitle(_ title: String) {
        guard !pane.isBrowser else { return }
        let now = CACurrentMediaTime()
        let pane = PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        let lastWrite = terminalEventState.lastTerminalTitleStoreWrite
        switch ObservableStoreWriteThrottle.decide(
            now: now,
            lastWriteAt: lastWrite?.pane == pane ? lastWrite?.at : nil,
            minInterval: Self.terminalTitleStoreWriteMinInterval
        ) {
        case .writeNow:
            cancelPendingTerminalTitleWrite()
            commitTerminalTitle(title, writtenAt: now)
        case .deferBy(let delay):
            scheduleThrottledTerminalTitleWrite(title, after: delay)
        }
    }

    /// Both callers replace the single tracking slot. Cancel its owner even
    /// if the view has changed panes. Otherwise an A → B → A switch can let
    /// A's untracked write pass the pane guard, overwrite a newer title and
    /// clear the newer entry before the quit flush.
    ///
    /// A pane that emits no new title after a switch can lose its pending
    /// title. That is safer than committing a stale one over a newer value.
    private func cancelPendingTerminalTitleWrite() {
        terminalEventState.terminalTitleThrottleWorkItem?.item.cancel()
        terminalEventState.terminalTitleThrottleWorkItem = nil
    }

    private func scheduleThrottledTerminalTitleWrite(
        _ title: String,
        after delay: TimeInterval
    ) {
        let pane = PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        cancelPendingTerminalTitleWrite()

        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Unconditional: every path that replaces or clears the slot now
                // cancels the item it evicts, and a cancelled item never enters
                // this body — so the slot can only be holding THIS item here.
                self.terminalEventState.terminalTitleThrottleWorkItem = nil
                guard
                    DeferredPaneEventDispatchGuard.shouldApply(
                        capturedSessionID: pane.sessionID,
                        capturedPaneID: pane.paneID,
                        currentSessionID: self.sessionID,
                        currentPaneID: self.paneID
                    )
                else { return }
                self.commitTerminalTitle(title, writtenAt: CACurrentMediaTime())
            }
        }
        terminalEventState.terminalTitleThrottleWorkItem = (workItem, pane, title)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func commitTerminalTitle(_ title: String, writtenAt: TimeInterval) {
        terminalEventState.lastTerminalTitleStoreWrite = (
            PaneStoreWriteKey(sessionID: sessionID, paneID: paneID), writtenAt
        )
        let previous = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)
        sessionStore.updatePane(
            sessionID: sessionID,
            paneID: paneID,
            title: title,
            localShellOwnsTerminal: localShellOwnsTerminal(
                sample: foregroundProcessSample(includeLibprocSample: false)
            )
        )
        if let current = sessionStore.session(id: sessionID)?.layout.pane(id: paneID) {
            synchronizeRemotePwdGeneration(sessionID: sessionID, current: current)
        }
        qualifyPendingRemotePwd(previous: previous)
    }

    /// Flushes rather than drops: `disposeNativeSurface` also fronts the
    /// command-bridge heal, where the pane outlives the surface and would
    /// otherwise keep a spinner frame as its title.
    ///
    /// Commits the title directly instead of via `perform()`, which does not
    /// consume the pending `asyncAfter` and would leave the item to fire again
    /// at its original deadline over a newer title.
    func flushTerminalTitleThrottle() {
        guard let pending = terminalEventState.terminalTitleThrottleWorkItem else { return }
        terminalEventState.terminalTitleThrottleWorkItem = nil
        terminalEventState.lastTerminalTitleStoreWrite = nil
        pending.item.cancel()
        guard
            DeferredPaneEventDispatchGuard.shouldApply(
                capturedSessionID: pending.pane.sessionID,
                capturedPaneID: pending.pane.paneID,
                currentSessionID: sessionID,
                currentPaneID: paneID
            )
        else { return }
        commitTerminalTitle(pending.title, writtenAt: CACurrentMediaTime())
    }

    func updateWorkingDirectory(_ workingDirectory: String) {
        guard !pane.isBrowser else { return }
        advanceRemotePwdGeneration()
        // Ordinary native PWD actions passed Ghostty's local-host check.
        // Managed remote cwd comes only from qualified raw reports or the daemon.
        guard sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.executionPlan == .local else { return }
        sessionStore.updatePane(
            sessionID: sessionID,
            paneID: paneID,
            workingDirectory: workingDirectory
        )
    }

    func updateProgressReport(_ progressReport: TerminalProgressReport) {
        scheduleProgressReportExpiry(for: progressReport)
        writeProgressReportThrottled(progressReport)
    }

    /// Invalidates any pending auto-clear and, for a report that's still
    /// visible, re-arms a fresh one. See `terminalEventState.progressReportExpiryWorkItem`.
    private func scheduleProgressReportExpiry(for progressReport: TerminalProgressReport) {
        terminalEventState.progressReportExpiryWorkItem?.cancel()
        terminalEventState.progressReportExpiryWorkItem = nil

        guard progressReport.isVisible else {
            return
        }

        let sessionID = sessionID
        let paneID = paneID
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.terminalEventState.progressReportExpiryWorkItem = nil
                // `update(session:pane:...)` can re-point this NSView at a
                // different pane while the timer was pending — only clear
                // the pane that actually armed it.
                guard
                    DeferredPaneEventDispatchGuard.shouldApply(
                        capturedSessionID: sessionID,
                        capturedPaneID: paneID,
                        currentSessionID: self.sessionID,
                        currentPaneID: self.paneID
                    )
                else { return }
                self.updateProgressReport(TerminalProgressReport(state: .remove))
            }
        }
        terminalEventState.progressReportExpiryWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.progressReportExpiryInterval,
            execute: workItem
        )
    }

    /// Trailing-edge rate limit for the actual store write. See
    /// `ObservableStoreWriteThrottle`.
    private func writeProgressReportThrottled(_ progressReport: TerminalProgressReport) {
        let now = CACurrentMediaTime()
        let pane = PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        let lastWrite = terminalEventState.lastProgressReportStoreWrite
        switch ObservableStoreWriteThrottle.decide(
            now: now,
            lastWriteAt: lastWrite?.pane == pane ? lastWrite?.at : nil,
            minInterval: Self.progressReportStoreWriteMinInterval
        ) {
        case .writeNow:
            cancelPendingProgressReportWrite()
            commitProgressReport(progressReport, writtenAt: now)
        case .deferBy(let delay):
            scheduleThrottledProgressReportWrite(progressReport, after: delay)
        }
    }

    /// Replaces any prior pending write so only the LATEST report lands when
    /// the window closes — a fast finish (…97%, 100%, remove) can't have its
    /// terminal state dropped by an earlier tick's deferred write.
    private func scheduleThrottledProgressReportWrite(
        _ progressReport: TerminalProgressReport,
        after delay: TimeInterval
    ) {
        let pane = PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        cancelPendingProgressReportWrite()

        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.terminalEventState.progressReportThrottleWorkItem = nil
                // Same pane-recycle hazard as the expiry timer above.
                guard
                    DeferredPaneEventDispatchGuard.shouldApply(
                        capturedSessionID: pane.sessionID,
                        capturedPaneID: pane.paneID,
                        currentSessionID: self.sessionID,
                        currentPaneID: self.paneID
                    )
                else { return }
                self.commitProgressReport(progressReport, writtenAt: CACurrentMediaTime())
            }
        }
        terminalEventState.progressReportThrottleWorkItem = (workItem, pane)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelPendingProgressReportWrite() {
        terminalEventState.progressReportThrottleWorkItem?.item.cancel()
        terminalEventState.progressReportThrottleWorkItem = nil
    }

    private func commitProgressReport(_ progressReport: TerminalProgressReport, writtenAt: TimeInterval) {
        terminalEventState.lastProgressReportStoreWrite = (
            PaneStoreWriteKey(sessionID: sessionID, paneID: paneID), writtenAt
        )
        sessionStore.updatePane(
            sessionID: sessionID,
            paneID: paneID,
            progressReport: progressReport
        )
    }

    func applyVisibleAgentSample(
        _ visibleText: String?, agentText: String?, now: TimeInterval, liveAgentKind: AgentKind,
        foregroundCommand: String?, foregroundIncarnation: AgentForegroundIncarnation?
    ) {
        guard sessionStore.session(id: sessionID)?.layout.pane(id: paneID) != nil else { return }
        let visibleTextChanged = visibleText != nil && visibleText != terminalEventState.lastAccessibilityReportedVisibleText
        let agentTextChanged = agentText != nil && agentText != terminalEventState.lastObservedAgentText
        // Accessibility follows the viewport the user is reading, independently of active Codex controls.
        if visibleTextChanged, let visibleText {
            accessibilityViewportChanged(to: visibleText)
            detectPullRequestLinks(in: visibleText)
        }
        guard let agentText else { return }
        if let question = terminalEventState.codexQuestion,
            let current = foregroundIncarnation, let previous = question.incarnation,
            current != previous
        {
            terminalEventState.codexQuestion = nil
            terminalEventState.lastDetectedVisibleText = ""
        }
        guard
            visibleTextChanged || agentTextChanged
                || terminalEventState.hasUnevaluatedVisibleText(
                    agentText, liveAgentKind: liveAgentKind, foregroundIncarnation: foregroundIncarnation)
        else {
            return
        }

        if agentTextChanged {
            terminalEventState.lastObservedAgentText = agentText
        }

        terminalEventState.hasObservedAgentActivity =
            terminalEventState.hasObservedAgentActivity
            || terminalEventState.agentOutputDetector.observesAgentContext(in: agentText)

        // Agent text changed: the underlying process is producing output.
        // Mark this as agent activity even if no state transition follows,
        // so a long-running `.thinking` task keeps its quit-risk freshness.
        // Conversely, when the process exits and text stops changing, no
        // marks happen and the staleness threshold catches the dead state.
        if agentTextChanged, terminalEventState.hasObservedAgentActivity {
            sessionStore.markAgentActivityObserved(id: sessionID, paneID: paneID)
        }

        detectVisibleAgentOutput(
            agentText, now: now, liveAgentKind: liveAgentKind, foregroundCommand: foregroundCommand,
            foregroundIncarnation: foregroundIncarnation)
    }
}
