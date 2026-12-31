import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit
import OSLog

struct ForegroundProcessSample: Sendable {
    var hasLiveSurface: Bool
    var processExited: Bool = false
    var pid: pid_t?
    var comm: String?
    var foregroundHasChildren: Bool?
}

extension GhosttySurfaceNSView {
    func localShellOwnsTerminal(sample: ForegroundProcessSample?) -> Bool {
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

    /// One sampling pass for the close-confirmation snapshot, keeping the
    /// libproc sample inside the surface while returning its two public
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
    func foregroundProcessLivenessAndSample(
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
                // `.bridged` here would read as "verified idle".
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

    /// Foreground evidence for the document-nudge prompt gate.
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

    /// Field diagnostics for the document-nudge evidence chain.
    private nonisolated static let nudgeGateLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "DocumentNudgeGate"
    )

    @MainActor
    func foregroundProcessSample(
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
        guard !pane.isBrowser else { return nil }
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
    /// generation check. Mirrors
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

    /// Passive "agent exited, shell survived" detector: when an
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
        guard !pane.isBrowser else { return }
        // Live store read, not the view's captured pane snapshot: after a
        // reset the snapshot stays non-shell until the next SwiftUI update
        // pass, which would re-probe (and re-announce) every sampler tick.
        let livePane = sessionStore.session(id: sessionID)?
            .layout.pane(id: paneID)
        let promptIsAway = promptMarkerIsAwayFromPrompt()
        let shouldProbe = shouldProbeForeground(livePane, promptIsAway: promptIsAway)
        let foregroundProcess = foregroundProcessLivenessAndSample(
            includeLibprocSample: shouldProbe
        )
        let foregroundCommand =
            if shouldProbe, commandBridgeSessionID != nil {
                commandBridgeEnactor.foregroundComm()
            } else {
                foregroundProcess.sample?.comm
            }
        recordSSHForeground(foregroundCommand)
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
            attemptsRemaining: &remainingSSHForegroundProbes,
            limit: Self.pendingSSHForegroundProbeLimit
        )

        resetAgentChromeIfEnteringSSH(justObservedSSHClient: justObservedSSHClient)

        refreshForegroundAgent(foregroundCommand, liveness: foregroundProcess.liveness)
    }
    private func shouldProbeForeground(_ livePane: TerminalPane?, promptIsAway: Bool?) -> Bool {
        return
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
                        || remainingSSHForegroundProbes > 0,
                    hasObservedAgentActivity: terminalEventState.hasObservedAgentActivity,
                    shellHasForegroundCommand: pane.agentKind == .shell
                        && (promptIsAway ?? false)
                )
            } ?? false

    }
    private func recordSSHForeground(_ foregroundCommand: String?) {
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

    }
    private func refreshForegroundAgent(_ foregroundCommand: String?, liveness: ForegroundProcessLiveness) {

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
            ?? foregroundCommand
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
                liveness: liveness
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

}
