import AwesoMuxBridgeProtocol
import Foundation

public struct TerminalPane: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var terminalSessionID: TerminalSessionID {
        didSet {
            if terminalSessionID != oldValue {
                remoteFileContext = nil
                resetOutputNotification()
            }
        }
    }
    public var terminalBackendMetadata: TerminalBackendMetadata {
        didSet { if terminalBackendMetadata != oldValue { remoteFileContext = nil } }
    }
    public let isBrowser: Bool
    public internal(set) var browserOrigin: String?
    public var isLocalBrowserSource: Bool {
        executionPlan == .local && remoteHost == nil && pendingRemoteSSHTarget == nil
    }

    public static let browserTitle = "Terminal Browser"

    public static func loopbackBrowserOrigin(_ target: String?) -> String? {
        guard let target, let url = URLComponents(string: target),
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = url.host?.lowercased(), ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host),
            url.user == nil, url.password == nil
        else { return nil }

        let address = host == "::1" ? "[::1]" : host
        return "\(scheme)://\(address)" + (url.port.map { ":\($0)" } ?? "")
    }

    public var title: String
    /// True once the user (or a programmatic rename) pinned a custom title, so
    /// the live OSC 0/2 terminal title stops overwriting it. Mirrors
    /// `TerminalSession.isTitleUserEdited`. Reset clears it. Persisted.
    public var isTitleUserEdited: Bool
    public var workingDirectory: String
    /// Durable authority for where this pane executes and who owns its
    /// persistent terminal session. Observed title/connection metadata below
    /// may enrich presentation but never retarget this plan.
    public var executionPlan: PaneExecutionPlan {
        didSet {
            if executionPlan != oldValue {
                remoteFileContext = nil
                resetOutputNotification()
            }
        }
    }
    /// Decode-only migration marker. Missing legacy plan state is represented
    /// as a local placeholder until a group-aware restore reducer replaces it.
    /// Excluded from Codable/equality/hash and discharged before restored state
    /// becomes usable.
    var hasExplicitExecutionPlan: Bool
    /// The pane's name-plate tint, shown on the per-pane title bar. `nil` = the
    /// default neutral chrome band; there is no inheritance. Persisted.
    public var color: PaneColor?
    /// The remote host when this pane is in an SSH/remote session, else nil.
    /// Detected from the terminal title and cleared by a local OSC 7 pwd event
    /// (see `RemoteSessionDetector` / `SessionStore.updatePane`). **Ephemeral —
    /// deliberately excluded from `Codable`:** restore retains declared location
    /// through `executionPlan`, while this observed signal starts empty until the
    /// live shell proves the connection's presentation state.
    public var remoteHost: String?
    /// Runtime-only SSH target captured from the submitted `ssh` command. This
    /// may be an SSH config alias, unlike `remoteHost`, which comes from the
    /// remote prompt.
    public var remoteSSHTarget: String?
    /// Explicit runtime-only context for independent, confirmed file reads.
    public var remoteFileContext: RemoteFileContext? = nil
    /// Runtime-only one-shot state for the automatic managed-workspace offer.
    /// The safely observed target remains available for an explicit conversion.
    public var hasConsumedManagedSSHWorkspaceOffer: Bool
    /// Runtime-only submitted SSH target retained for explicit managed conversion
    /// while terminal signals try to prove the pane actually became remote.
    public var pendingRemoteSSHTarget: String?
    /// True after process sampling observes work started for the pending SSH
    /// command. An idle sample may clear the target only after this transition,
    /// so the normal pre-exec idle-shell window cannot discard it.
    public var hasObservedPendingRemoteSSHProcess: Bool
    /// True after the observed SSH client put its terminal into raw mode. SSH
    /// keeps the terminal line-buffered while it asks for passwords or host-key
    /// confirmation, so this is the earliest local evidence that login finished.
    public var hasObservedRemoteSSHLogin: Bool
    /// Runtime-only health for the current remote connection. This is intentionally
    /// excluded from persistence with `remoteHost`; restored panes start active
    /// until live terminal signals prove they are remote/stale.
    public var remoteConnectionHealth: RemoteConnectionHealth
    /// Runtime-only directory explicitly reported by the remote terminal through
    /// OSC 7 / Ghostty's PWD action. Title-derived paths must never populate this
    /// field. It suggests an editable Markdown base, never read authorization.
    public var remoteWorkingDirectory: String?
    /// Runtime-only cache of the most recent live OSC 0/2 terminal title, kept
    /// even while `isTitleUserEdited` freezes the displayed `title`. Reset reads
    /// it to re-adopt the current terminal title without a round-trip to the
    /// surface. Deliberately excluded from Codable/equality/hash like the other
    /// runtime-only fields — it changes on every prompt redraw and nothing
    /// renders it.
    public var liveTerminalTitle: String?

    /// True while durable or confirmed remote observations are attached to this
    /// locally executing pane. Used by agent-launch gating and other safety
    /// checks that must not treat a merely submitted `ssh` offer as remote yet.
    public var hasObservedManagedSSH: Bool {
        executionPlan == .local
            && (remoteHost != nil || remoteSSHTarget != nil
                || hasConsumedManagedSSHWorkspaceOffer)
    }

    /// True while runtime remote observations are attached to this locally
    /// executing pane. Single definition shared by the managed-SSH clear path
    /// and the agent-exit probe gate so the two can't drift.
    public var hasManagedSSHObservation: Bool {
        hasObservedManagedSSH
            || (executionPlan == .local
                && (pendingRemoteSSHTarget != nil
                    || hasObservedPendingRemoteSSHProcess))
    }

    // Events update individual panes. The
    // session derives a loudest-pane rollup from these — see `SessionAgentRollup`.
    public var agentKind: AgentKind
    /// Whether `agentKind` was established by this pane's own runtime-event
    /// stream (hooks) rather than guessed from scraped viewport text. A
    /// hook-proven kind may not be overruled by another provider's stream
    /// (nested child processes); a text guess must yield to the first genuine
    /// event, or one stray "claude code" string in scrollback would mislabel
    /// the pane for its whole lifetime. Persisted so a restored pane keeps the
    /// distinction across relaunches.
    public var agentKindIsRuntimeEstablished: Bool
    public var agentExecutionState: AgentExecutionState
    public var attentionReason: AttentionReason?
    public var unreadNotificationCount: Int {
        didSet {
            if unreadNotificationCount == 0 {
                unreadPermissionPromptCount = 0
                unreadOutputNotificationReason = nil
            }
        }
    }
    // Runtime queue accounting: draining a seen prompt must not debit a later notification.
    var pendingPermissionPromptCount = 0
    var unreadPermissionPromptCount = 0
    // One generic credit survives masking by permission attention; clocks are monotonic and runtime-only.
    var unreadOutputNotificationReason: AttentionReason?
    var lastOutputNotificationAt: TimeInterval?
    var outputNotificationSeenAt: TimeInterval?

    mutating func resetOutputNotification() {
        if let reason = unreadOutputNotificationReason {
            if attentionReason == reason { attentionReason = nil }
            unreadNotificationCount = max(0, unreadNotificationCount - 1)
        }
        unreadOutputNotificationReason = nil
        lastOutputNotificationAt = nil
        outputNotificationSeenAt = nil
    }

    public var canMarkSeen: Bool {
        unreadNotificationCount > 0 || (attentionReason != nil && attentionReason?.awaitsExplicitAnswer != true)
    }
    /// Wall-clock time of the most recent execution-state mutation. Runtime-only;
    /// not persisted. Used to demote stale active states in quit-risk checks.
    public var lastAgentStateChangeAt: Date
    /// Runtime-only, debounced prompt-marker activity for shell presentation.
    /// Separate from `needsTerminalQuitConfirmation`: quit safety uses the raw
    /// immediate signal, while chrome uses this display-friendly state.
    public var shellActivity: ShellActivity
    /// Runtime-only mirror of libghostty's `ghostty_surface_needs_confirm_quit`
    /// — true when the prompt-marker signal reports the cursor is not at a
    /// prompt. Refreshed from the Ghostty runtime; never persisted. Complements
    /// `agentState` so shell panes running real work also get the quit-confirm
    /// prompt.
    public var needsTerminalQuitConfirmation: Bool
    /// Runtime-only trust gate for `needsTerminalQuitConfirmation`. Ghostty's
    /// initial state looks "away from prompt" until the first OSC-133 prompt
    /// marker proves that the signal is live.
    public var terminalPromptObserved: Bool
    /// Runtime-only sampled foreground-process liveness — the primary
    /// quit-risk signal. Set from the Ghostty runtime via the quit-confirmation
    /// sync seam; never persisted (excluded from Codable/equality like the other
    /// runtime-only fields). Default `.unsampled` = no live local process, the
    /// safe default for un-mounted panes (lazy-mount invariant).
    public var foregroundProcessLiveness: ForegroundProcessLiveness
    /// Runtime-only sampled foreground process name (`p_comm`), if available.
    /// Used to match against tagged `agentKind` before naming the agent in
    /// confirmation dialogs. Deliberately excluded from
    /// Codable/equality/hash like other runtime-only fields.
    public var sampledComm: String?
    /// Runtime-only remote process evidence. This is deliberately separate
    /// from OSC-133 and local process-tree liveness: neither signal is rewritten
    /// to pretend it observed the other.
    public var remoteConnectionGeneration: String?
    public var remoteForegroundLivenessSnapshot: RemoteForegroundLivenessSnapshot?
    /// Runtime-only revocation token for evidence captured before connectivity
    /// changed. It does not diagnose the SSH connection or alter its identity.
    public var remoteConnectivityEpoch: UUID = UUID()
    /// Runtime-only OSC 9;4 progress report. A restored pane starts absent until
    /// the live terminal process announces its current operation again.
    public var progressReport: TerminalProgressReport?
    /// Runtime-only reconnect affordance for a remote pane whose bridge died.
    /// `nil` = normal. Deliberately excluded from `Codable`: on restore the
    /// normal attach path runs and re-derives this fresh if the host is
    /// genuinely still down, so a persisted flag would have no reliable clear
    /// path for a re-attach to an existing daemon (see `CodingKeys`).
    public var remoteReconnect: RemoteReconnectState? = nil
    /// Runtime-only links observed under the pointer in this pane. Deliberately
    /// excluded from Codable/equality/hash so high-frequency hover updates do
    /// not become persisted workspace state or unrelated render identity.
    public var recentLinks: RecentTerminalLinks = .init()

    public init(
        id: UUID = UUID(),
        terminalSessionID: TerminalSessionID = .generate(),
        terminalBackendMetadata: TerminalBackendMetadata = .empty,
        title: String,
        isTitleUserEdited: Bool = false,
        workingDirectory: String,
        color: PaneColor? = nil,
        remoteHost: String? = nil,
        remoteSSHTarget: String? = nil,
        hasConsumedManagedSSHWorkspaceOffer: Bool = false,
        pendingRemoteSSHTarget: String? = nil,
        hasObservedPendingRemoteSSHProcess: Bool = false,
        hasObservedRemoteSSHLogin: Bool = false,
        remoteConnectionHealth: RemoteConnectionHealth = .active,
        remoteWorkingDirectory: String? = nil,
        liveTerminalTitle: String? = nil,
        agentKind: AgentKind = .shell,
        agentKindIsRuntimeEstablished: Bool = false,
        agentState: AgentState? = nil,
        agentExecutionState: AgentExecutionState? = nil,
        attentionReason: AttentionReason? = nil,
        lastAgentStateChangeAt: Date = Date(),
        shellActivity: ShellActivity = .idle,
        needsTerminalQuitConfirmation: Bool = false,
        terminalPromptObserved: Bool? = nil,
        foregroundProcessLiveness: ForegroundProcessLiveness = .unsampled,
        sampledComm: String? = nil,
        remoteConnectionGeneration: String? = nil,
        remoteForegroundLivenessSnapshot: RemoteForegroundLivenessSnapshot? = nil,
        progressReport: TerminalProgressReport? = nil,
        unreadNotificationCount: Int = 0,
        executionPlan: PaneExecutionPlan,
        isBrowser: Bool = false,
        browserOrigin: String? = nil
    ) {
        self.id = id
        self.isBrowser = isBrowser
        self.browserOrigin = Self.loopbackBrowserOrigin(browserOrigin)
        self.terminalSessionID = terminalSessionID
        self.terminalBackendMetadata = terminalBackendMetadata
        self.title = title
        self.isTitleUserEdited = isTitleUserEdited
        self.workingDirectory = workingDirectory
        self.executionPlan = executionPlan
        hasExplicitExecutionPlan = true
        self.color = color
        self.remoteHost = remoteHost
        self.remoteSSHTarget = remoteSSHTarget
        self.hasConsumedManagedSSHWorkspaceOffer = hasConsumedManagedSSHWorkspaceOffer
        self.pendingRemoteSSHTarget = pendingRemoteSSHTarget
        self.hasObservedPendingRemoteSSHProcess = hasObservedPendingRemoteSSHProcess
        self.hasObservedRemoteSSHLogin = hasObservedRemoteSSHLogin
        self.remoteConnectionHealth = remoteConnectionHealth
        self.remoteWorkingDirectory = remoteWorkingDirectory
        self.liveTerminalTitle = liveTerminalTitle
        self.agentKind = agentKind
        self.agentKindIsRuntimeEstablished = agentKindIsRuntimeEstablished
        self.agentExecutionState =
            agentExecutionState
            ?? agentState?.executionState
            ?? agentKind.initialSessionState.executionState
            ?? .idle
        self.attentionReason = attentionReason ?? agentState?.attentionReason
        self.lastAgentStateChangeAt = lastAgentStateChangeAt
        self.shellActivity = shellActivity
        self.needsTerminalQuitConfirmation = needsTerminalQuitConfirmation
        self.terminalPromptObserved = terminalPromptObserved ?? needsTerminalQuitConfirmation
        self.foregroundProcessLiveness = foregroundProcessLiveness
        self.sampledComm = sampledComm
        self.remoteConnectionGeneration = remoteConnectionGeneration
        self.remoteForegroundLivenessSnapshot = remoteForegroundLivenessSnapshot
        self.progressReport = progressReport
        self.unreadNotificationCount = unreadNotificationCount
    }

    /// - Parameter attentionClearIsAuthoritative: `true` only when the prompt is
    ///   known resolved or unanswerable (see
    ///   `WorkspaceAttentionReducer.SessionUpdate.attentionClearIsAuthoritative`).
    ///   An inferred clear must not retract a reason that `awaitsExplicitAnswer`
    ///   — the legacy path is a full display-state replacement, so any late
    ///   "still running" inference would otherwise drop a live prompt within a
    ///   second of it appearing.
    public mutating func applyLegacyAgentState(
        _ state: AgentState,
        clearsAttentionForExecutionState: Bool,
        attentionClearIsAuthoritative: Bool = false
    ) {
        if let executionState = state.executionState {
            agentExecutionState = executionState
            if clearsAttentionForExecutionState,
                attentionClearIsAuthoritative || attentionReason?.awaitsExplicitAnswer != true
            {
                attentionReason = nil
            }
        } else if let attentionReason = state.attentionReason {
            applyAttentionReasonWithoutDowngrade(attentionReason)
        }
    }

    /// Assigns `reason` unless a higher-priority reason is already pending.
    /// Single definition of the no-downgrade rule, shared by
    /// `applyLegacyAgentState` above and `WorkspaceAttentionReducer.updatePane`.
    ///
    /// The legacy display state `.needsAttention` projects to `.unknown`
    /// (priority 0), so an unguarded write let any producer merely re-asserting
    /// "this pane is loud" — generic background output through
    /// `markSessionNeedsAttention`, or the visible-text detector — demote a
    /// permission prompt the user still had to answer, dropping the workspace
    /// out of the sidebar's Needs Input section while it kept painting the full
    /// attention cue.
    ///
    /// Equal priority still writes: the rule is strictly "no downgrade", so
    /// same-rank reasons stay last-write-wins.
    ///
    /// Returns whether the field changed, so callers can track mutation.
    @discardableResult
    mutating func applyAttentionReasonWithoutDowngrade(_ reason: AttentionReason) -> Bool {
        if let current = attentionReason, current.priority > reason.priority {
            return false
        }
        guard attentionReason != reason else { return false }
        attentionReason = reason
        return true
    }
}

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
