import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit
import OSLog

private struct ForegroundProcessSample: Sendable {
    var hasLiveSurface: Bool
    var processExited: Bool = false
    var pid: pid_t?
    var comm: String?
    var foregroundHasChildren: Bool?
}

extension GhosttySurfaceNSView {
    private func localShellOwnsTerminal(sample: ForegroundProcessSample?) -> Bool {
        if commandBridgeSessionID == nil {
            guard let sample, sample.hasLiveSurface, !sample.processExited,
                let pid = sample.pid
            else { return false }
            return ProcessLivenessProbe.localShellOwnsTerminal(shellPID: pid)
        }
        guard let incarnation = commandBridgeEnactor.respawnLedger.lastIncarnation,
            ProcessLivenessProbe.matchesDaemonIncarnation(incarnation),
            let daemonPID = pid_t(exactly: incarnation.pid)
        else { return false }
        return ProcessLivenessProbe.localShellOwnsTerminal(daemonPID: daemonPID)
    }

    /// Sample foreground-process liveness for the quit gate. Bridged panes are
    /// authoritatively safe (work survives quit); otherwise classify from
    /// libghostty's foreground pid + a libproc child check.
    @MainActor
    func foregroundProcessLiveness() -> ForegroundProcessLiveness {
        foregroundProcessLivenessAndSample().liveness
    }

    /// One sampling pass for the close-confirmation snapshot, keeping the
    /// private libproc sample inside this file while returning its two public
    /// facts together.
    @MainActor
    func terminalQuitConfirmationLivenessAndComm() -> (
        liveness: ForegroundProcessLiveness,
        sampledComm: String?
    ) {
        let result = foregroundProcessLivenessAndSample()
        return (
            result.liveness,
            sampledForegroundComm(sample: result.sample)
        )
    }

    @MainActor
    private func foregroundProcessLivenessAndSample(
        includeLibprocSample: Bool = true
    ) -> (
        liveness: ForegroundProcessLiveness,
        sample: ForegroundProcessSample?
    ) {
        if commandBridgeSessionID != nil {
            guard includeLibprocSample else { return (.bridgedIndeterminate, nil) }
            guard
                let incarnation = commandBridgeEnactor.respawnLedger.lastIncarnation,
                let daemonPID = pid_t(exactly: incarnation.pid),
                ProcessLivenessProbe.matchesDaemonIncarnation(incarnation)
            else {
                // No current daemon incarnation means there is no trusted pid
                // to walk. Still quit-safe (daemon-backed), but close-risk stays unproven —
                // `.bridged` here would read as "verified idle" (issue #190).
                return (.bridgedIndeterminate, nil)
            }
            return (
                ProcessLivenessProbe.bridgedLiveness(daemonPID: daemonPID),
                nil
            )
        }
        let sample = foregroundProcessSample(includeLibprocSample: includeLibprocSample)
        guard sample.hasLiveSurface else {
            return (.unsampled, sample)
        }
        guard !sample.processExited else {
            return (.exited, sample)
        }
        return (
            ForegroundProcessLiveness.classify(
                processExited: false,
                foregroundComm: sample.comm,
                foregroundHasChildren: sample.foregroundHasChildren
            ),
            sample
        )
    }

    /// Sampled foreground process command (`p_comm`), if available.
    /// Used by the quit/close confirmation snapshot to pass `sampledComm` to `TerminalPane`.
    @MainActor
    private func sampledForegroundComm(sample: ForegroundProcessSample? = nil) -> String? {
        if commandBridgeSessionID != nil {
            return commandBridgeEnactor.foregroundComm()
        }
        let sample = sample ?? foregroundProcessSample()
        guard sample.hasLiveSurface, !sample.processExited else { return nil }
        return sample.comm
    }

    /// Foreground evidence for the document-nudge prompt gate (INT-569).
    /// Bridged panes read the daemon's foreground process group via the
    /// command bridge; non-bridged local panes reuse the quit-gate sampler —
    /// libghostty tracks the surface's foreground pid directly, so the same
    /// p_comm evidence exists without a bridge session. Nil = no usable
    /// evidence; every consumer treats it as deny (fail closed).
    @MainActor
    func documentNudgeForegroundComm() -> String? {
        if commandBridgeSessionID != nil {
            return commandBridgeEnactor.foregroundComm()
        }
        let sample = foregroundProcessSample()
        guard sample.hasLiveSurface, !sample.processExited, let comm = sample.comm else {
            Self.nudgeGateLogger.info(
                "nudge probe: pane \(self.paneID.uuidString, privacy: .public) non-bridged sample denied (liveSurface=\(sample.hasLiveSurface, privacy: .public) exited=\(sample.processExited, privacy: .public) commResolved=\(sample.comm != nil, privacy: .public))"
            )
            return nil
        }
        return comm
    }

    /// INT-569 field diagnostics for the document-nudge evidence chain.
    private nonisolated static let nudgeGateLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "DocumentNudgeGate"
    )

    @MainActor
    private func foregroundProcessSample(
        includeLibprocSample: Bool = true
    ) -> ForegroundProcessSample {
        guard let surface else {
            return ForegroundProcessSample(hasLiveSurface: false)
        }
        if ghostty_surface_process_exited(surface) {
            return ForegroundProcessSample(hasLiveSurface: true, processExited: true)
        }
        guard let pid = pid_t(exactly: ghostty_surface_foreground_pid(surface)), pid > 0 else {
            return ForegroundProcessSample(hasLiveSurface: true)
        }
        guard includeLibprocSample else {
            return ForegroundProcessSample(hasLiveSurface: true, pid: pid)
        }
        let comm = ProcessLivenessProbe.foregroundComm(pid: pid)
        let hasChildren: Bool?
        if let comm, ShellRecognition.isRecognizedShell(comm) {
            hasChildren = ProcessLivenessProbe.hasChildrenInOwnSession(pid: pid)
        } else {
            hasChildren = nil
        }
        return ForegroundProcessSample(
            hasLiveSurface: true,
            pid: pid,
            comm: comm,
            foregroundHasChildren: hasChildren
        )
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

    @MainActor
    func localAPIProcessSource() -> LocalAPIProcessSource? {
        if commandBridgeSessionID != nil {
            guard let daemon = commandBridgeEnactor.respawnLedger.lastIncarnation else { return nil }
            return .daemon(daemon)
        }
        guard let surface, !ghostty_surface_process_exited(surface),
            let pid = pid_t(exactly: ghostty_surface_foreground_pid(surface)), pid > 0
        else { return nil }
        return .foreground(pid)
    }

    /// Foreground-process incarnation for the document-nudge prompt gate's
    /// generation check (INT-569 follow-up). Mirrors
    /// `documentNudgeForegroundComm()`'s bridged/non-bridged branching so the
    /// same probe backs both the comm-name evidence and the pid/start-time
    /// evidence. Nil = no usable evidence; the gate fails closed on nil.
    ///
    /// The bridged branch deliberately does NOT use
    /// `commandBridgeEnactor.respawnLedger.lastIncarnation` (the DAEMON's own
    /// pid/createdAt) — a persistent bridged session's daemon survives the
    /// user quitting and restarting the agent CLI inside it, so the daemon
    /// incarnation staying fixed across a CLI relaunch would silently
    /// re-trust the fresh, unverified process. It walks to the actual
    /// foreground process INSIDE that daemon session instead, same as
    /// `documentNudgeForegroundComm()` does for its comm-name evidence.
    @MainActor
    func documentNudgeForegroundGeneration() -> AgentForegroundIncarnation? {
        if commandBridgeSessionID != nil {
            guard
                let rawDaemonPID = commandBridgeEnactor.respawnLedger.lastIncarnation?.pid,
                let daemonPID = pid_t(exactly: rawDaemonPID),
                let foregroundPID = ProcessLivenessProbe.terminalForegroundPID(daemonPID: daemonPID),
                let startedAt = ProcessLivenessProbe.processStartTime(pid: foregroundPID)
            else {
                return nil
            }
            return AgentForegroundIncarnation(pid: Int(foregroundPID), startedAt: startedAt)
        }
        let sample = foregroundProcessSample()
        guard sample.hasLiveSurface, !sample.processExited, let pid = sample.pid,
            let startedAt = ProcessLivenessProbe.processStartTime(pid: pid)
        else {
            return nil
        }
        return AgentForegroundIncarnation(pid: Int(pid), startedAt: startedAt)
    }

    /// Passive "agent exited, shell survived" detector (INT-552): when an
    /// agent-tagged pane's sampled foreground is an idle shell, the agent
    /// process is gone, so synthesize the same `.sessionEnd` reset a
    /// trustworthy quit hook would have delivered.
    ///
    /// Startup-race invariant: hook events execute from inside the
    /// already-running agent process, so by the time any event tags this pane
    /// with an agent kind the foreground pid has already transitioned off the
    /// shell — the sampler cannot observe a pre-exec idle-shell window and
    /// immediately undo a fresh kind.
    @MainActor
    func detectAgentExitedToShell() {
        // Live store read, not the view's captured pane snapshot: after a
        // reset the snapshot stays non-shell until the next SwiftUI update
        // pass, which would re-probe (and re-announce) every sampler tick.
        let livePane = sessionStore.session(id: sessionID)?
            .layout.pane(id: paneID)
        let promptIsAway = promptMarkerIsAwayFromPrompt()
        let shouldProbe =
            livePane.map { pane in
                // The away-from-prompt marker (cheap libghostty read) keeps the
                // comm fast-path below alive for untagged shells: an agent
                // launched via an alias or with a TUI that clears its launch
                // line has no text signature, so the running-command window is
                // the only signal that there is something worth recognizing.
                // Idle shells at their prompt still skip libproc entirely.
                Self.shouldProbeForAgentExit(
                    agentKind: pane.agentKind,
                    hasManagedSSHObservation: pane.hasManagedSSHObservation,
                    mayProbeManagedSSHObservation: pane.pendingRemoteSSHTarget == nil
                        || pane.hasObservedPendingRemoteSSHProcess
                        || pane.remoteHost != nil
                        || pane.remoteSSHTarget != nil
                        || pendingSSHForegroundProbeAttemptsRemaining > 0,
                    hasObservedAgentActivity: terminalEventState.hasObservedAgentActivity,
                    shellHasForegroundCommand: pane.agentKind == .shell
                        && (promptIsAway ?? false)
                )
            } ?? false
        let foregroundProcess = foregroundProcessLivenessAndSample(
            includeLibprocSample: shouldProbe
        )
        let foregroundCommand =
            if shouldProbe, commandBridgeSessionID != nil {
                commandBridgeEnactor.foregroundComm()
            } else {
                foregroundProcess.sample?.comm
            }
        if let foregroundCommand,
            ShellRecognition.normalizedCommandName(foregroundCommand) == "ssh"
        {
            if terminalEventState.sshForegroundObservation == nil {
                // SSH may become observable after its first (now static) frame.
                terminalEventState.lastDetectedAgentKind = nil
            }
            terminalEventState.sshForegroundObservation = (
                PaneStoreWriteKey(sessionID: sessionID, paneID: paneID), foregroundCommand, CACurrentMediaTime()
            )
        } else {
            terminalEventState.sshForegroundObservation = nil
        }
        let justObservedSSHClient = sessionStore.clearManagedSSHObservationIfExitedToLocalShell(
            sessionID: sessionID,
            paneID: paneID,
            liveness: foregroundProcess.liveness,
            foregroundCommand: foregroundCommand,
            localShellOwnsTerminal: livePane.map {
                $0.hasObservedManagedSSH || $0.hasObservedPendingRemoteSSHProcess
            } == true
                && localShellOwnsTerminal(sample: foregroundProcess.sample)
        )
        noteRemoteSSHLoginIfObserved(
            foregroundCommand: foregroundCommand,
            sample: foregroundProcess.sample
        )
        Self.updatePendingSSHForegroundProbeBudget(
            pendingTarget: livePane?.pendingRemoteSSHTarget,
            hasObservedPendingRemoteSSHProcess:
                livePane?.hasObservedPendingRemoteSSHProcess == true,
            shouldProbe: shouldProbe,
            pendingTargetIdentity: &pendingSSHForegroundProbeTarget,
            attemptsRemaining: &pendingSSHForegroundProbeAttemptsRemaining,
            limit: Self.pendingSSHForegroundProbeLimit
        )

        resetAgentChromeIfEnteringSSH(justObservedSSHClient: justObservedSSHClient)

        // Codex's SessionStart hook arrives batched with the first prompt, so a
        // fresh Codex pane shows the generic shell icon until the user types —
        // and its fragile text signature (splash banner / prompt-anchored
        // launch) may never match. The live foreground `comm` is authoritative:
        // tag the pane Codex the moment its process is in front, mirroring the
        // OpenCode/Grok fast-path. This also gives the liveness reset below a
        // correctly-tagged pane once the agent exits back to the shell.
        //
        // Managed SSH: local `p_comm` is the ssh client. Prefer a fresh remote
        // helper `comm` so a far-host Hermes/Codex process can reclaim a
        // text-guessed Claude tag.
        let recognitionComm =
            sessionStore.session(id: sessionID)?
            .layout.pane(id: paneID)?.freshRemoteForegroundComm()
            ?? foregroundProcess.sample?.comm
        if let foregroundAgentKind = AgentProcessRecognition.agentKind(forCommand: recognitionComm) {
            applyDetectedAgentOutput(
                AgentOutputDetection(
                    state: .waiting,
                    agentKind: foregroundAgentKind,
                    agentKindIsAuthoritative: true
                ))
        }

        guard
            let agentKind = sessionStore.session(id: sessionID)?
                .layout.pane(id: paneID)?.agentKind,
            agentKind != .shell
        else {
            return
        }
        let remoteLiveness = sessionStore.session(id: sessionID)?
            .layout.pane(id: paneID)?.freshRemoteForegroundLiveness()
        let shouldReset =
            AgentLivenessPolicy.shouldResetAgentChrome(
                agentKind: agentKind,
                liveness: foregroundProcess.liveness
            )
            || remoteLiveness.map {
                AgentLivenessPolicy.shouldResetAgentChrome(
                    agentKind: agentKind,
                    remoteLiveness: $0
                )
            } == true
        guard shouldReset else {
            return
        }
        // App-synthesized from process liveness, not parsed from the agent
        // side channel. `.unknown` source + nil kind passes the consent gate
        // by design — this resets our own state rather than accepting
        // provider input — and routing through the shared wrapper keeps
        // detector suppression and VoiceOver announcements consistent with
        // real hook-delivered session-end events.
        applyAgentRuntimeEvent(
            AgentRuntimeEvent(
                source: .unknown,
                executionState: .idle,
                phase: .sessionEnd
            ))
    }

    /// A titleless SSH connection gives no remote signal that login finished,
    /// so read the terminal mode the local client leaves behind.
    @MainActor
    private func noteRemoteSSHLoginIfObserved(
        foregroundCommand: String?,
        sample: ForegroundProcessSample?
    ) {
        guard let foregroundCommand,
            ShellRecognition.normalizedCommandName(foregroundCommand) == "ssh",
            let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
            pane.hasObservedPendingRemoteSSHProcess, !pane.hasObservedRemoteSSHLogin
        else { return }
        let terminalMemberPID: pid_t?
        if commandBridgeSessionID == nil {
            terminalMemberPID = sample?.pid
        } else if let incarnation = commandBridgeEnactor.respawnLedger.lastIncarnation,
            ProcessLivenessProbe.matchesDaemonIncarnation(incarnation),
            let daemonPID = pid_t(exactly: incarnation.pid)
        {
            terminalMemberPID = ProcessLivenessProbe.terminalForegroundPID(daemonPID: daemonPID)
        } else {
            terminalMemberPID = nil
        }
        guard let terminalMemberPID,
            ProcessLivenessProbe.controllingTerminalIsRaw(pid: terminalMemberPID) == true
        else { return }
        sessionStore.noteRemoteSSHLoginObserved(sessionID: sessionID, paneID: paneID)
    }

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
        pendingSSHForegroundProbeAttemptsRemaining = Self.pendingSSHForegroundProbeLimit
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

    // No `draw(_:)` override: libghostty owns presentation on its own renderer
    // thread (vsync-paced CVDisplayLink, `vendor/ghostty/src/renderer/generic.zig`),
    // exactly as Ghostty.app's `SurfaceView_AppKit` does. We used to ALSO call
    // `ghostty_surface_draw` synchronously from `draw(_:)`, which under a chatty
    // PTY fired at up to 120Hz/pane and forced a redundant main-thread present on
    // top of the renderer thread — starving the main thread and stalling scroll
    // (blank-until-catch-up, SGR-report leak). The passive shell/agent samplers
    // that used to piggyback on `draw()` now run from one runtime-owned task.

    func updateTerminalTitle(_ title: String) {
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

    /// Cancels the pending write whatever pane armed it, because both call sites
    /// overwrite the single tracking slot regardless of who owns it. Scoping the
    /// cancel to the current pane left a foreign item queued but untracked, and a
    /// later `A → B → A` repoint let that orphan pass the guard a second time and
    /// commit its stale title over a newer one — while its own pane-keyed cleanup
    /// cleared the newer entry on the way out, so the quit flush then found
    /// nothing to land.
    ///
    /// Deliberately lossy in one interleaving: if the view leaves a pane mid-window
    /// and returns without that pane emitting another title, its last title is
    /// dropped rather than delivered late. Losing the newest title is preferable to
    /// committing a stale one over it, and a live pane re-emits within the window.
    /// `pendingTitleIsDroppedRatherThanLandingStale` pins the trade. Upgrade path if
    /// that ever bites: pane-keyed pending state with bounded eviction, not a
    /// narrower cancel.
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

    static let visibleTextChangeThrottle: TimeInterval = 0.5

    func sampleAgentStateFromVisibleText() {
        guard surface != nil, windowIsVisible else { return }
        let now = CACurrentMediaTime()
        guard now - terminalEventState.lastAgentDetectionSample >= Self.visibleTextChangeThrottle else {
            return
        }

        terminalEventState.lastAgentDetectionSample = now
        let visibleText = visibleTerminalText()
        let sshCommand = unmanagedSSHForeground(now: now)
        let liveKindForGate = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.agentKind ?? .shell
        // Current controls must never come from user-scrollable history.
        let agentText = liveKindForGate == .codex || sshCommand != nil ? terminalText(relativeTo: GHOSTTY_POINT_ACTIVE) : visibleText
        guard visibleText != nil || agentText != nil else { return }
        // Pending questions need identity retries even without a text repaint.
        let foregroundIncarnation =
            agentText != nil
                && (agentText != terminalEventState.lastDetectedVisibleText || liveKindForGate != terminalEventState.lastDetectedAgentKind
                    || terminalEventState.codexQuestion != nil)
            ? codexQuestionForegroundIncarnation() : terminalEventState.lastDetectedForegroundIncarnation
        let evaluationPending =
            agentText.map {
                terminalEventState.hasUnevaluatedVisibleText(
                    $0, liveAgentKind: liveKindForGate, foregroundIncarnation: foregroundIncarnation)
            } ?? false
        guard
            (visibleText != nil && visibleText != terminalEventState.lastAccessibilityReportedVisibleText)
                || (agentText != nil && agentText != terminalEventState.lastObservedAgentText)
                || evaluationPending
        else { return }
        let foregroundCommand: String?
        if let sshCommand {
            foregroundCommand = sshCommand
        } else if agentText != nil, liveKindForGate == .codex {
            foregroundCommand =
                sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.freshRemoteForegroundComm()
                ?? documentNudgeForegroundComm()
        } else {
            foregroundCommand = nil
        }
        applyVisibleAgentSample(
            visibleText, agentText: agentText, now: now, liveAgentKind: liveKindForGate,
            foregroundCommand: foregroundCommand, foregroundIncarnation: foregroundIncarnation)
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

        if let foregroundCommand, ShellRecognition.normalizedCommandName(foregroundCommand) == "ssh",
            terminalEventState.sshForegroundObservation != nil
        {
            guard let command = unmanagedSSHForeground(now: now) else { return }
            if let controls = UnmanagedSSHAgentIdentity.detectedControls(inActiveText: agentText) {
                applyUnmanagedSSHControls(controls, text: agentText, command: command, now: now)
                return
            }
        }

        // The stored kind and observed-context latch can outlive Codex. Only
        // its current foreground process may lend context to bannerless output.
        if liveAgentKind == .codex {
            guard AgentProcessRecognition.agentKind(forCommand: foregroundCommand) == .codex
            else { return }
        }

        guard
            terminalEventState.consumeVisibleTextForDetection(
                agentText, now: now, liveAgentKind: liveAgentKind, foregroundIncarnation: foregroundIncarnation)
        else { return }

        let detection = terminalEventState.agentOutputDetector.detectedOutput(
            in: agentText,
            assumingAgentContext: terminalEventState.hasObservedAgentActivity,
            liveAgentKind: liveAgentKind
        )
        if detection?.isLiveCodexQuestion != true {
            updateCodexQuestion(detection, foregroundIncarnation: foregroundIncarnation)
        }
        // Register the episode after applying it so later samples can suppress duplicate unread.
        defer {
            if detection?.isLiveCodexQuestion == true {
                updateCodexQuestion(detection, foregroundIncarnation: foregroundIncarnation)
            }
        }
        let cue =
            detection?.isLiveCodexQuestion != true
                && (detection?.state == .needsAttention || terminalEventState.lastAcceptedAttentionCue != nil)
            ? terminalEventState.agentOutputDetector.attentionCue(
                in: agentText, liveAgentKind: liveAgentKind, inferredAgentKind: detection?.agentKind) : nil
        applyVisibleTextAgentOutput(detection, attentionCue: cue, now: now)
    }

    func applyVisibleTextAgentOutput(_ detection: AgentOutputDetection?, attentionCue: String?, now: TimeInterval) {
        let attentionCue = detection?.isLiveCodexQuestion == true ? nil : attentionCue
        if attentionCue == nil {
            terminalEventState.lastAcceptedAttentionCue = nil
        }
        guard let detection else { return }
        terminalEventState.hasObservedAgentActivity = true
        if shouldSuppressVisibleTextState(detection.state, now: now) {
            return
        }
        applyDetectedAgentOutput(detection, attentionCue: detection.state == .needsAttention ? attentionCue : nil)
    }

    func liveAgentHooksDelivered(for liveAgentKind: AgentKind) -> Bool {
        guard liveAgentKind.requiresDeliveredHooksForAuthority else { return true }
        guard let delivered = terminalEventState.codexHooksDelivered,
            delivered.pane == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        else { return false }
        guard let current = documentNudgeForegroundGeneration() else {
            // An unavailable sample cannot prove the hooked process is still in front.
            return false
        }
        return delivered.incarnation == current
    }

    func shouldSuppressVisibleTextState(_ detectedState: AgentState, now: TimeInterval) -> Bool {
        terminalEventState.visibleTextAgentStateReducer.shouldSuppressVisibleTextState(
            detectedState: detectedState,
            now: now,
            lastRuntimeEventAppliedAt: terminalEventState.lastRuntimeEventAppliedAt,
            lastRuntimeAttentionEventAppliedAt: terminalEventState.lastRuntimeAttentionEventAppliedAt,
            liveDisplayState: Self.visibleTextSuppressionLiveState(
                in: sessionStore.session(id: sessionID),
                paneID: paneID
            )
        )
    }

    /// The live display state visible-text suppression compares against: THIS
    /// pane's own state, never the session's loudest-pane fold. A sibling pane
    /// already needing attention must not mask this pane detecting its own
    /// `.needsAttention` (M4 / INT-504 review).
    static func visibleTextSuppressionLiveState(
        in session: TerminalSession?,
        paneID: TerminalPane.ID
    ) -> AgentState? {
        session?.layout.pane(id: paneID)?.agentState
    }

    func visibleTerminalText() -> String? {
        terminalText(relativeTo: GHOSTTY_POINT_VIEWPORT)
    }

    private func terminalText(relativeTo tag: ghostty_point_tag_e) -> String? {
        guard let surface else {
            return nil
        }

        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: tag,
                coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                x: 0,
                y: 0
            ),
            bottom_right: ghostty_point_s(
                tag: tag,
                coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                x: 0,
                y: 0
            ),
            rectangle: false
        )
        return readTerminalText(surface: surface, selection: selection)
    }

    private func unmanagedSSHForeground(now: TimeInterval) -> String? {
        guard let observation = terminalEventState.sshForegroundObservation,
            observation.pane == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID),
            (0..<1).contains(now - observation.sampledAt),
            let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
            pane.executionPlan == .local,
            !pane.agentKindIsRuntimeEstablished,
            pane.freshRemoteForegroundComm() == nil
        else { return nil }
        return observation.command
    }

    private func applyUnmanagedSSHControls(
        _ controls: (kind: AgentKind, state: AgentState?), text: String, command: String, now: TimeInterval
    ) {
        guard
            terminalEventState.consumeVisibleTextForDetection(
                text, now: now, liveAgentKind: controls.kind)
        else { return }
        terminalEventState.hasObservedAgentActivity = true
        _ = sessionStore.applyUnmanagedSSHAgentIdentity(
            id: sessionID, paneID: paneID, agentKind: controls.kind, foregroundCommand: command)
        // The local shell stays busy for the entire SSH connection. Only the
        // remote controls can show a turn boundary. Preserve attention and unread.
        guard let state = controls.state,
            let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
            pane.agentKind == controls.kind, pane.agentExecutionState != state.executionState,
            pane.agentExecutionState != .error,
            !shouldSuppressVisibleTextState(state, now: now)
        else { return }
        if sessionStore.applyDetectedAgentState(
            id: sessionID, paneID: paneID, detectedState: state, clearsAttention: false),
            pane.attentionReason == nil
        {
            announce(
                terminalEventState.visibleTextAgentStateReducer.announcementIntent(
                    priorDisplayState: pane.agentState, newDisplayState: state))
        }
    }

    private func readTerminalText(surface: ghostty_surface_t, selection: ghostty_selection_s) -> String? {
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else {
            return nil
        }
        // ghostty_surface_read_text hands back C-owned text; release it with
        // Ghostty's matching free API after a successful read.
        defer { ghostty_surface_free_text(surface, &text) }

        return String(cString: text.text)
    }

    func applyDetectedAgentState(_ detectedState: AgentState) {
        applyDetectedAgentOutput(AgentOutputDetection(state: detectedState))
    }

    func applyDetectedAgentOutput(_ detection: AgentOutputDetection, attentionCue: String? = nil) {
        if let attentionCue, terminalEventState.lastAcceptedAttentionCue == attentionCue { return }
        // Drop late detector ticks that arrive after the session has been
        // closed/removed from the store. Without this guard, the announcement
        // posts even though the store mutation would no-op below — speaking a
        // transition that didn't actually happen.
        guard let liveSession = sessionStore.session(id: sessionID), liveSession.layout.pane(id: paneID) != nil else {
            return
        }
        // Grok's Settings opt-in gates both installed hooks and text identity;
        // when off, a detected `grok` session must not adopt the Grok kind.
        // Strip only the kind here so non-Grok state cues keep flowing.
        var detection = detection
        if detection.agentKind == .grok, !grokIconEnabled {
            detection.agentKind = nil
        }
        if detection.agentKind == .openCode,
            !enabledAgentRuntimeFileDropSources.contains(.openCode)
        {
            detection.agentKind = nil
        }
        let livePane = liveSession.layout.pane(id: paneID)
        let liveAgentKind = livePane?.agentKind ?? .shell
        let liveDisplayState = livePane?.agentState ?? .idle
        let liveExecutionState = livePane?.agentExecutionState ?? .idle
        let hooksDelivered = liveAgentHooksDelivered(for: liveAgentKind)
        let decision = terminalEventState.visibleTextAgentStateReducer.visibleTextDecision(
            detectedState: detection.state,
            detectedAgentKind: detection.agentKind,
            detectedKindIsAuthoritative: detection.agentKindIsAuthoritative,
            isLiveCodexQuestion: detection.isLiveCodexQuestion,
            liveAgentKind: liveAgentKind,
            liveAgentHooksDelivered: hooksDelivered,
            liveExecutionState: liveExecutionState,
            liveDisplayState: liveDisplayState,
            liveAttentionReason: livePane?.attentionReason,
            terminalIsActiveForAttention: sessionIsSelectedInKeyWindow || terminalIsFocused
        )
        if detection.state == .needsAttention, liveDisplayState == .needsAttention,
            let attentionCue,
            livePane?.terminalSessionID == pane.terminalSessionID,
            livePane?.executionPlan == pane.executionPlan,
            terminalEventState.visibleTextAgentStateReducer.canObserveAttentionCue(
                liveAgentKind: liveAgentKind, liveAgentHooksDelivered: hooksDelivered)
        {
            // A bell may already represent attention; seeing its prompt still establishes the cue episode.
            terminalEventState.lastAcceptedAttentionCue = attentionCue
        }
        guard decision.shouldApply else {
            return
        }

        // Identity-only waiting can clear sticky thinking only when the shell
        // is quiet. Mid-turn inference may drop live cues while tools are still
        // about to run; this includes Codex panes without delivered hooks.
        var applyState = decision.shouldApplyState ? detection.state : nil
        if applyState == .waiting,
            (liveAgentKind.usesIdentityWaitingToClearThinking || !hooksDelivered),
            (liveExecutionState == .thinking || liveDisplayState == .thinking),
            livePane?.shellActivity == .busy
        {
            applyState = nil
            if decision.agentKind == nil {
                return
            }
        }

        // Stale-error cleanup is independent of the agent-state mutation: an
        // ended pane that suppresses the heuristic update must still drop
        // lingering error paint when the visible text moves past the error.
        if decision.shouldClearStaleError {
            clearStaleErrorState()
        }

        let repeatsObservedQuestion =
            detection.isLiveCodexQuestion
            && terminalEventState.codexQuestion?.pane == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        let applied = sessionStore.applyDetectedAgentState(
            id: sessionID,
            paneID: paneID,
            detectedState: applyState,
            agentKind: decision.agentKind,
            isLiveCodexQuestion: applyState == .needsAttention && detection.isLiveCodexQuestion,
            clearsAttention: applyState != nil ? decision.clearsAttention : false,
            clearsUnreadNotifications: applyState != nil ? decision.clearsUnreadNotifications : false,
            unreadNotificationDelta: applyState != nil && !repeatsObservedQuestion ? decision.unreadNotificationDelta : 0
        )
        guard applied else { return }
        if applyState == .needsAttention, let attentionCue {
            terminalEventState.lastAcceptedAttentionCue = attentionCue
        }

        if applyState != nil || decision.agentKind != nil {
            announce(decision.announcementIntent)
        }
    }

    func announce(_ intent: AgentStateAnnouncementIntent) {
        switch intent {
        case .errorEntered:
            TerminalAccessibilityAnnouncer.announceErrorEntered()
        case .errorCleared:
            TerminalAccessibilityAnnouncer.announceErrorCleared()
        case .errorClearedAndWaiting:
            TerminalAccessibilityAnnouncer.announceErrorClearedAndWaitingForInput(
                sessionTitle: liveSessionTitle(),
                paneDescriptor: livePaneDescriptorForAnnouncement()
            )
        case .waitingEntered:
            TerminalAccessibilityAnnouncer.announceWaitingForInput(
                sessionTitle: liveSessionTitle(),
                paneDescriptor: livePaneDescriptorForAnnouncement()
            )
        case .none:
            break
        }
    }

    private func liveSessionTitle() -> String {
        sessionStore.session(id: sessionID)?.title ?? ""
    }

    /// Pane identity is only spoken when the session has multiple terminal
    /// panes — in a single-pane session it would just repeat the session
    /// context as noise. The tree-order ordinal is the guaranteed
    /// discriminator (pane titles can be duplicated or blank by design); the
    /// title is appended when present as the human-friendly half.
    private func livePaneDescriptorForAnnouncement() -> String? {
        guard let session = sessionStore.session(id: sessionID) else {
            return nil
        }
        let panes = session.panes
        guard panes.count > 1,
            let index = panes.firstIndex(where: { $0.id == paneID })
        else {
            return nil
        }
        let title = panes[index].title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "pane \(index + 1)" : "pane \(index + 1), \(title)"
    }

    func applyAgentRuntimeEvent(_ event: AgentRuntimeEvent) {
        guard AgentRuntimeConsent(enabledFileDropSources: enabledAgentRuntimeFileDropSources).allows(event) else {
            return
        }

        // `.rename` events flow through the same `sessionStore.applyAgentRuntimeEvent`
        // path as state events now — the reducer resolves them to a pane-title
        // action AFTER the (eventID, timestamp) dedupe + staleness guards, so a
        // replayed/out-of-order rename can't overwrite a newer title. (It used to
        // bypass the reducer here.) The title-only contract + nil-title-drop now
        // live in the reducer.

        // Capture the pre-apply state so we can fire VoiceOver announcements
        // that match the detector-driven path. Read THIS pane's state, not the
        // session-level loudest-pane fold: the event mutates one pane, so a
        // sibling pane holding a louder state would otherwise mask this pane's
        // error transition and the announcement (and `clearStaleErrorState`)
        // would never fire (INT-504 — matches the per-pane detector path).
        let priorPane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)
        let priorState = priorPane?.agentState
        let applied = sessionStore.applyAgentRuntimeEvent(
            event,
            to: sessionID,
            paneID: paneID,
            terminalIsFocused: terminalIsFocused
        )
        guard applied else { return }
        let updatedPane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)
        invalidateObservedCodexQuestion(
            in: sessionStore, at: PaneStoreWriteKey(sessionID: sessionID, paneID: paneID),
            previousAttentionReason: priorPane?.attentionReason, sessionEnded: event.phase == .sessionEnd)

        // Session end returns the pane to plain shell, so drop the agent-
        // context latch too: with it armed, an ordinary shell command's
        // nonzero exit would flow through stateForCommandFinished(agentWasActive:
        // true) and paint agent done/error chrome on a pane that no longer
        // hosts an agent — chrome a never-agent shell pane never gets
        // (cross-model review, INT-552). Leftover on-screen agent markers can
        // legitimately re-arm the latch via observesAgentContext; that is the
        // visible-text heuristic's own scope, not suppressed here.
        if event.phase == .sessionEnd {
            terminalEventState.hasObservedAgentActivity = false
            terminalEventState.codexHooksDelivered = nil
            terminalEventState.codexQuestion = nil
        } else if event.source == .codex, event.phase != .rename,
            let incarnation = documentNudgeForegroundGeneration()
        {
            terminalEventState.codexHooksDelivered = (
                PaneStoreWriteKey(sessionID: sessionID, paneID: paneID), incarnation
            )
        }

        // Only state-bearing events suppress the visible-text detector,
        // and only after the store actually accepted the event — a
        // rejected dedupe/stale event shouldn't mute the fallback.
        let suppressionDecision =
            terminalEventState.visibleTextAgentStateReducer
            .runtimeEventSuppressionDecision(
                state: event.state,
                executionState: event.executionState,
                attentionReason: event.attentionReason
            )
        if suppressionDecision.shouldRecordStateEvent {
            let appliedAt = CACurrentMediaTime()
            terminalEventState.lastRuntimeEventAppliedAt = appliedAt
            if suppressionDecision.shouldRecordAttentionEvent {
                terminalEventState.lastRuntimeAttentionEventAppliedAt = appliedAt
            }
        }

        // Mirror the detector-path accessibility announcements for error
        // transitions so VoiceOver users hear the same signal regardless
        // of which channel produced the state change. The needsAttention
        // path owns its own announcement (see applyDetectedAgentState).
        let newState = updatedPane?.agentState
        // Trusted-generation stamp for the document-nudge prompt gate
        // (INT-569 follow-up): this is the ONLY path that may set
        // `terminalEventState.verifiedWaitingForegroundIncarnation`, and only for an event that
        // ITSELF asserts `.waiting` (`assertsWaitingExecutionState`) — not
        // merely because the pane's resulting display state happens to
        // already read `.waiting`. Without the assertion check, ANY accepted
        // event on an already-`.waiting` pane (a title-only `.rename`, a
        // tool-lifecycle event, a same-state repeat) would re-sample and
        // re-stamp trust for whatever process is CURRENTLY foreground — even
        // though that event proved nothing about it, reopening exactly the
        // relaunch spoof window this gate exists to close (review finding).
        //
        // A hook moving the pane away from `.waiting` clears the stamp, so a
        // later detector-only re-affirmation of `.waiting` can't inherit
        // stale trust. Anything else (an accepted, non-asserting event while
        // the pane is still legitimately `.waiting`) leaves the existing
        // trusted generation untouched — `verdict` re-checks it against the
        // CURRENT foreground process at click time regardless.
        if event.assertsWaitingExecutionState, newState == .waiting {
            terminalEventState.verifiedWaitingForegroundIncarnation = documentNudgeForegroundGeneration()
        } else if newState != .waiting {
            terminalEventState.verifiedWaitingForegroundIncarnation = nil
        }
        let announcementIntent = terminalEventState.visibleTextAgentStateReducer.announcementIntent(
            priorDisplayState: priorState,
            newDisplayState: newState
        )
        if announcementIntent.clearsStaleError {
            clearStaleErrorState()
        }
        announce(announcementIntent)
    }

    func invalidateObservedCodexQuestion(
        in store: SessionStore, at key: PaneStoreWriteKey, previousAttentionReason: AttentionReason?, sessionEnded: Bool = false
    ) {
        guard sessionStore === store,
            key == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID),
            terminalEventState.codexQuestion?.pane == key,
            let livePane = store.session(id: key.sessionID)?.layout.pane(id: key.paneID),
            sessionEnded || previousAttentionReason != livePane.attentionReason
        else { return }
        if sessionEnded { terminalEventState.codexQuestion = nil }
        terminalEventState.lastDetectedAgentKind = nil
    }

    private func codexQuestionForegroundIncarnation() -> AgentForegroundIncarnation? {
        guard let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
            pane.agentKind == .codex, pane.executionPlan == .local, pane.freshRemoteForegroundComm() == nil,
            AgentProcessRecognition.agentKind(forCommand: documentNudgeForegroundComm()) == .codex
        else { return nil }
        return documentNudgeForegroundGeneration()
    }

    func updateCodexQuestion(_ detection: AgentOutputDetection?, foregroundIncarnation: AgentForegroundIncarnation?) {
        let key = PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        guard sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.agentKind == .codex else {
            terminalEventState.codexQuestion = nil
            return
        }
        if let question = terminalEventState.codexQuestion,
            question.pane != key
                || (foregroundIncarnation != nil && question.incarnation != nil
                    && question.incarnation != foregroundIncarnation)
        {
            terminalEventState.codexQuestion = nil
        }
        if detection?.isLiveCodexQuestion == true {
            if terminalEventState.codexQuestion == nil || foregroundIncarnation != nil {
                terminalEventState.codexQuestion = (key, foregroundIncarnation)
            }
        } else if detection?.codexUI == .composer, let foregroundIncarnation,
            terminalEventState.codexQuestion?.incarnation == foregroundIncarnation
        {
            _ = sessionStore.resolveObservedCodexQuestion(id: sessionID, paneID: paneID)
            terminalEventState.codexQuestion = nil
        }
    }

    func markNeedsAttentionPromptAnswered() {
        runtime.cancelCommandRetry(toPane: paneID)
        if runtime.restartedSessionNotices[paneID]?.kind == .freshShell {
            runtime.clearSessionRestartNotice(for: paneID, afterLayout: true)
        }
        guard let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID) else {
            terminalEventState.codexQuestion = nil
            return
        }
        if pane.agentKind == .codex,
            let question = terminalEventState.codexQuestion,
            question.pane == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        {
            // Editing/navigation is not an answer; only the same process's positive normal UI resolves this question.
            if let previous = question.incarnation, let current = codexQuestionForegroundIncarnation(), current != previous {
                terminalEventState.codexQuestion = nil
            } else {
                return
            }
        }
        terminalEventState.codexQuestion = nil
        sessionStore.markNeedsAttentionPromptAnswered(id: sessionID, paneID: paneID)
    }
}
