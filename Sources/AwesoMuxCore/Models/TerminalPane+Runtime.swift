import AwesoMuxBridgeProtocol
import Foundation

public extension TerminalPane {
    /// Host identity used by remote presentation and conservative safety gates.
    /// A durable SSH plan always wins; title-derived observation and a submitted
    /// target whose process was observed are presentation-only fallbacks.
    var remotePresentationHost: String? {
        if let target = executionPlan.remoteTarget {
            return target.sshDestination
        }
        if let remoteHost {
            let trimmed = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        guard hasObservedPendingRemoteSSHProcess, let pendingRemoteSSHTarget else { return nil }
        let trimmed = pendingRemoteSSHTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Read-only projection of `agentExecutionState` + `attentionReason`. Mutate the
    /// durable fields directly, or call `applyLegacyAgentState(_:_:)`.
    var agentState: AgentState {
        AgentDisplayState(
            executionState: agentExecutionState,
            attentionReason: attentionReason
        )
    }

    /// The display state the chrome should show for this pane. For agent panes
    /// it is `agentState`; for shells it collapses ordinary execution states to
    /// idle/running keyed on debounced `shellActivity`, but still surfaces an
    /// explicit attention reason or a terminal error.
    var effectiveChromeState: AgentState {
        guard agentKind == .shell else {
            return agentState
        }

        if attentionReason != nil {
            return agentState
        }

        if agentExecutionState == .error {
            return agentState
        }
        if let remote = freshRemoteForegroundLiveness() {
            switch remote {
            case .idleShell:
                return .idle
            case .busyShell, .liveCommand:
                return .running
            case .indeterminate, .sessionNotFound:
                break
            }
        }

        switch agentExecutionState {
        case .done:
            // A shell's `.done` can be stale after an exited agent returns to
            // the prompt; never project it as active chrome. The prompt marker
            // can also remain away-from-prompt after a real Claude turn exits,
            // so a busy fallback would just swap the stuck checkmark for a stuck
            // play badge. `.error` still shows through; it has its own clear
            // path via clearStaleErrorState.
            return .idle
        case .idle, .running, .waiting, .thinking, .output:
            return shellActivity == .busy ? .running : .idle
        case .error:
            return agentState  // handled above
        }
    }

    /// How long an active execution state (`.running` / `.thinking` / `.output`)
    /// is trusted before quit-risk checks treat it as stale and ignore it.
    /// Guards against `AgentState` drifting from process reality.
    static let staleAgentActivityThreshold: TimeInterval = 60
    static let remoteLivenessFreshnessThreshold: TimeInterval = 8

    /// Remote-owned panes expose a local stream only after a carrier was spawned.
    var localTerminalSessionName: String? {
        guard !isBrowser else { return nil }
        return executionPlan.remoteOwnedExecution == nil || terminalBackendMetadata == .amxRemoteCarrier
            ? terminalSessionID.rawValue : nil
    }

    /// Whether this pane would lose work if the app quit right now. Delegates to
    /// the pure `QuitRiskPolicy`: process liveness is primary, OSC-133
    /// away-from-prompt corroborates, agent-execution freshness is the fallback.
    func isQuitRisk(at now: Date = Date()) -> Bool {
        QuitRiskPolicy.decision(quitRiskInputs, at: now).isRisk
    }

    /// Whether CLOSING (destroying) this pane would lose work. Distinct from
    /// `isQuitRisk`: bridged panes survive app quit but not a close, which
    /// kills their daemon session too — see `QuitRiskPolicy.closeDecision`.
    func isCloseRisk(at now: Date = Date()) -> Bool {
        closeRiskReason(at: now) != nil
    }

    /// The full close-risk decision — used to log both the warn branch and the
    /// bridged silent-close branch.
    func closeRiskDecision(at now: Date = Date()) -> QuitRiskDecision {
        if let remote = freshRemoteForegroundLiveness(at: now) {
            return QuitRiskPolicy.remoteCloseDecision(
                quitRiskInputs,
                remoteLiveness: remote,
                at: now
            )
        }
        return QuitRiskPolicy.closeDecision(quitRiskInputs, at: now)
    }

    func freshRemoteForegroundLiveness(at now: Date = Date()) -> RemoteForegroundLiveness? {
        guard case .ssh(let execution) = executionPlan,
            execution.persistenceOwner == .localAmx,
            remoteConnectionHealth == .active,
            let snapshot = remoteForegroundLivenessSnapshot,
            snapshot.paneID == id,
            snapshot.terminalSessionID == terminalSessionID,
            snapshot.connectionGeneration == remoteConnectionGeneration,
            now.timeIntervalSince(snapshot.sampledAt) >= 0,
            now.timeIntervalSince(snapshot.sampledAt) <= Self.remoteLivenessFreshnessThreshold
        else { return nil }
        return snapshot.liveness
    }

    func freshRemoteForegroundComm(at now: Date = Date()) -> String? {
        guard freshRemoteForegroundLiveness(at: now) != nil else { return nil }
        return remoteForegroundLivenessSnapshot?.comm
    }

    /// The close-risk reason when `isCloseRisk` is true, nil when safe. Lets
    /// the confirmation dialog pick honest copy and log WHY it fired instead
    /// of discarding the reason.
    func closeRiskReason(at now: Date = Date()) -> QuitRiskReason? {
        let decision = closeRiskDecision(at: now)
        return decision.isRisk ? decision.reason : nil
    }

    private var quitRiskInputs: QuitRiskInputs {
        QuitRiskInputs(
            agentKind: agentKind,
            agentExecutionState: agentExecutionState,
            lastAgentStateChangeAt: lastAgentStateChangeAt,
            awayFromPrompt: needsTerminalQuitConfirmation,
            promptObserved: terminalPromptObserved,
            liveness: foregroundProcessLiveness
        )
    }

    /// The pane's contribution to a `SessionAgentRollup`.
    func agentSnapshot() -> PaneAgentSnapshot {
        PaneAgentSnapshot(
            paneID: id,
            agentKind: agentKind,
            state: effectiveChromeState,
            unread: unreadNotificationCount,
            needsAcknowledgement: attentionReason != nil,
            attentionReason: attentionReason,
            executionState: agentExecutionState
        )
    }

    // Equality covers identity + fields that directly render from the pane
    // value, but deliberately excludes runtime-only fields that render through
    // other projections (`shellActivity`, `needsTerminalQuitConfirmation`,
    // `terminalPromptObserved`, `lastAgentStateChangeAt`, `foregroundProcessLiveness`,
    // `remoteConnectionHealth`) — same exclusion as `Codable`. Chrome that
    // depends on those (e.g. a shell's busy/idle collapse) re-renders by
    // observing the session's `agentRollup`, NOT bare-pane equality; no view
    // diffs a `TerminalPane` directly (`ForEach` keys on `id`), so this can't
    // strand a render. Revisit if a view ever takes a `TerminalPane` as an
    // `Equatable` render trigger.
    //
    // `SidebarActivityInvalidationKey` no longer bottoms out here: it projects
    // only the roster fields it renders so title-only changes cannot reopen the
    // closed footer's equatable boundary.
    //
    // The command-bridge fields are excluded too: `terminalSessionID`
    // is durable backend identity that is 1:1 with `id` (a pane never changes
    // its session id), so it's redundant here; `terminalBackendMetadata` is
    // runtime-mutable (`empty` → `established` on attach) and nothing renders
    // it, so folding it into equality would spuriously re-render on establish —
    // the exact failure mode the runtime-field exclusion exists to prevent.
    static func == (lhs: TerminalPane, rhs: TerminalPane) -> Bool {
        lhs.id == rhs.id
            && lhs.isBrowser == rhs.isBrowser
            && lhs.browserOrigin == rhs.browserOrigin
            && lhs.title == rhs.title
            && lhs.isTitleUserEdited == rhs.isTitleUserEdited
            && lhs.workingDirectory == rhs.workingDirectory
            && lhs.executionPlan == rhs.executionPlan
            && lhs.color == rhs.color
            && lhs.remoteHost == rhs.remoteHost
            && lhs.remoteFileContext == rhs.remoteFileContext
            && lhs.remoteSSHTarget == rhs.remoteSSHTarget
            && lhs.pendingRemoteSSHTarget == rhs.pendingRemoteSSHTarget
            && lhs.agentKind == rhs.agentKind
            && lhs.agentExecutionState == rhs.agentExecutionState
            && lhs.attentionReason == rhs.attentionReason
            && lhs.progressReport == rhs.progressReport
            && lhs.unreadNotificationCount == rhs.unreadNotificationCount
            && lhs.remoteReconnect == rhs.remoteReconnect
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(isBrowser)
        hasher.combine(browserOrigin)
        hasher.combine(title)
        hasher.combine(isTitleUserEdited)
        hasher.combine(workingDirectory)
        hasher.combine(executionPlan)
        hasher.combine(color)
        hasher.combine(remoteHost)
        hasher.combine(remoteFileContext)
        hasher.combine(remoteSSHTarget)
        hasher.combine(pendingRemoteSSHTarget)
        hasher.combine(agentKind)
        hasher.combine(agentExecutionState)
        hasher.combine(attentionReason)
        hasher.combine(progressReport)
        hasher.combine(unreadNotificationCount)
        hasher.combine(remoteReconnect)
    }
}
