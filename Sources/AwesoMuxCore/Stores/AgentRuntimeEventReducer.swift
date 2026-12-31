import AwesoMuxBridgeProtocol
import Foundation

struct AgentRuntimeEventReducer: Sendable {
    enum Lifecycle: Sendable {
        case active
        case stopped
        case superseded
        case supersededStopped
        case ended

        var isEnded: Bool {
            self == .ended
        }

        var currentIsStopped: Bool {
            self == .stopped || self == .supersededStopped
        }

        var hasSupersededLifecycle: Bool {
            self == .superseded || self == .supersededStopped
        }

        mutating func start() {
            switch self {
            case .stopped, .superseded, .supersededStopped, .ended:
                self = .superseded
            case .active:
                self = .active
            }
        }

        mutating func stop() {
            switch self {
            case .active, .stopped:
                self = .stopped
            case .superseded, .supersededStopped:
                self = .supersededStopped
            case .ended:
                break
            }
        }
    }

    struct RuntimeEventState: Sendable {
        static let recentEventIDCapacity = 64
        var recentEventIDs: [String] = []
        var lastAppliedTimestamp: Date?
        // Whether any event was ever applied on this pane. Timestamps are
        // optional on the wire, so `lastAppliedTimestamp != nil` cannot stand
        // in for this: a timestamp-less stream would otherwise read as
        // "nothing applied" forever.
        var hasAppliedEvent = false
        var identityEpoch = UUID()
        var statusObservedAt: Date?
        // Arrival-order lifecycle state complements timestamps: it suppresses
        // both post-exit Stop events and an old SessionEnd delivered after a
        // stopped lifecycle has been superseded in the same pane.
        var lifecycle = Lifecycle.active
        // A turn-end Stop landed and nothing has started new work since.
        // Narrower than `lifecycle`, which tracks the whole session: this
        // resets on every `promptSubmit`/`toolStart`, so it means "between
        // turns", not "session over".
        var isBetweenTurns = false
        var suppressesHeuristicState = false
        // The provider-native session id of the agent currently running in this
        // pane, latched at SessionStart (or the first prompt submit, for a
        // missed SessionStart) and cleared when that session ends. Grok uses it
        // to keep child-agent lifecycle events from flipping the parent tile;
        // every provider uses it to prove that a buffered SessionEnd belongs to
        // the session it would reset.
        var providerSessionID: String?
        // Exact identity of the session that just ended. The live latch above
        // must still clear on sessionEnd — a new lifecycle's first event may
        // carry no id, and inheriting the old one would make it look like the
        // previous session. This copy is what Open Agent Transcript uses once
        // the pane is a shell, and it is dropped on the next SessionStart.
        var lastEndedTranscriptIdentity: AgentTranscriptIdentity?
        // Kind of the session that just ended, even when that kind cannot form
        // a transcript identity (OpenCode, Grok). Open Agent Transcript uses
        // this only for copy: it must still name the agent after the pane is a
        // shell, not claim the session is unknown.
        var lastEndedAgentKind: AgentKind?
        /// A recent user-input attempt that may have answered a permission
        /// prompt before its hook arrived. Runtime-only; used to suppress a
        /// stale `PermissionRequest` raise.
        var lastPermissionAnswerAttemptAt: Date?
        // Tool ids whose starts have applied in the current turn. Permission
        // hooks and tool ends use this to prove that an end belongs to the
        // blocked tool rather than older background or subagent work.
        var activeToolEventIDs: Set<String> = []
        var pendingPermissionToolEventID: String?
    }

    /// How long a permission-answer attempt remains evidence against a late
    /// `PermissionRequest` hook. Kept separate from
    /// `VisibleTextAgentStateReducer.runtimeEventSuppressionWindow` — that gate
    /// is about viewport inference, not user-input ordering.
    static let permissionAnswerAttemptFreshnessWindow: TimeInterval = 1.0

    /// A pane-title mutation a `.rename` event resolves to, applied by the store
    /// alongside the `update`. Routing rename through the reducer (rather than
    /// the surface bypassing it) means it inherits the same `(eventID, timestamp)`
    /// dedupe + staleness guards as state events, so a replayed or out-of-order
    /// rename can't overwrite a newer title.
    enum PaneTitleAction: Sendable, Equatable {
        case rename(String)
        case reset
    }

    enum DocumentPaneAction: Sendable, Equatable {
        case open(URL)
    }

    enum RecentLinkAction: Sendable, Equatable {
        case record(String)
    }

    struct Decision: Sendable {
        var update: WorkspaceAttentionReducer.SessionUpdate
        var appliesPaneUpdate: Bool
        var paneTitleAction: PaneTitleAction?
        var documentPaneAction: DocumentPaneAction?
        var recentLinkAction: RecentLinkAction?

        init(
            update: WorkspaceAttentionReducer.SessionUpdate,
            appliesPaneUpdate: Bool = true,
            paneTitleAction: PaneTitleAction? = nil,
            documentPaneAction: DocumentPaneAction? = nil,
            recentLinkAction: RecentLinkAction? = nil
        ) {
            self.update = update
            self.appliesPaneUpdate = appliesPaneUpdate
            self.paneTitleAction = paneTitleAction
            self.documentPaneAction = documentPaneAction
            self.recentLinkAction = recentLinkAction
        }
    }

    var stateByPaneID: [TerminalPane.ID: RuntimeEventState] = [:]

    func suppressesHeuristicState(for paneID: TerminalPane.ID) -> Bool {
        stateByPaneID[paneID]?.suppressesHeuristicState == true
    }

    /// The provider-native session id currently latched for a pane, if any.
    ///
    /// Runtime-only and deliberately so: it names the session running in that
    /// pane *now*. A durable "which session is this document" answer is
    /// `DocumentPane.agentTranscriptIdentity`, not this.
    func providerSessionID(for paneID: TerminalPane.ID) -> String? {
        stateByPaneID[paneID]?.providerSessionID
    }

    /// The exact session that ended in this pane, if this process still knows.
    ///
    /// Separate from the live latch: keeping that id across sessionEnd would
    /// let the next lifecycle inherit it. Nil after relaunch, and nil once a
    /// new SessionStart has begun.
    func lastEndedTranscriptIdentity(for paneID: TerminalPane.ID) -> AgentTranscriptIdentity? {
        stateByPaneID[paneID]?.lastEndedTranscriptIdentity
    }

    /// The kind of the session that ended in this pane, if this process still
    /// knows. Survives even when that kind has no transcript adapter, so the
    /// command can name OpenCode or Grok after exit instead of treating the
    /// pane as an unknown shell session.
    func lastEndedAgentKind(for paneID: TerminalPane.ID) -> AgentKind? {
        stateByPaneID[paneID]?.lastEndedAgentKind
    }

    mutating func recordPermissionAnswerAttempt(
        paneID: TerminalPane.ID,
        now: Date
    ) {
        var state = stateByPaneID[paneID] ?? RuntimeEventState()
        state.lastPermissionAnswerAttemptAt = now
        stateByPaneID[paneID] = state
    }

    mutating func decision(
        for event: AgentRuntimeEvent,
        currentSession: TerminalSession?,
        paneID: TerminalPane.ID,
        terminalIsFocused: Bool,
        now: Date
    ) -> Decision? {
        guard let currentSession,
            let currentPane = currentSession.layout.pane(id: paneID)
        else {
            // Full-rebuild pruning and explicit pane closure own cleanup. A
            // stale session lookup during a cross-workspace move must not erase
            // the still-live pane's runtime state.
            return nil
        }

        // First sight of a pane seeds `isBetweenTurns` from the pane's own
        // persisted execution state. The reducer's state is in-memory and rebuilt
        // empty on relaunch, but a restored pane at `.waiting` IS between turns —
        // without this seed, the first straggling `.toolEnd` from a job that
        // outlived the quit reproduces the exact bug the flag exists to stop.
        // Seeding only ever suppresses, so an over-broad `.waiting` (heuristic or
        // scraped) fails safe.
        var state =
            stateByPaneID[paneID]
            ?? RuntimeEventState(isBetweenTurns: currentPane.agentExecutionState == .waiting)
        // Invariant: the dedup (here) and staleness (below) guards return without
        // writing `state` back. That is only safe because nothing mutates the
        // local `state` before either guard — keep it that way, or persist on the
        // early-return paths so a future mutation isn't silently dropped.
        let dedupeKey = event.eventID.map { id in
            "\(id)|\(event.timestamp?.timeIntervalSince1970 ?? 0)"
        }
        if let key = dedupeKey, state.recentEventIDs.contains(key) {
            return nil
        }

        guard acceptsProvider(event, currentPane: currentPane, state: state) else { return nil }
        let decision: Decision?
        // Session exit is terminal: the agent is gone, so a full reset must apply
        // even if shutdown's timestamp lands at or before a recent turn-end Stop.
        // Bypass the staleness guard (the reset is idempotent) and latch the pane
        // so a later buffered Stop can't reapply waiting, re-peach it, or
        // resurrect the agent glyph.
        if event.phase == .sessionEnd {
            decision = endSession(event, currentPane: currentPane, now: now, state: &state)
        } else {
            guard isTimely(event, state: state) else { return nil }
            switch event.phase {
            case .rename, .openDocument:
                decision = documentOrTitleDecision(event, dedupeKey: dedupeKey, now: now, state: &state)
            default:
                updateLifecycle(event, state: &state)
                updateTurn(event, state: &state)
                decision = statusDecision(
                    event,
                    context: StatusContext(
                        currentPane: currentPane, terminalIsFocused: terminalIsFocused, now: now, dedupeKey: dedupeKey
                    ),
                    state: &state
                )
            }
        }
        if decision != nil { stateByPaneID[paneID] = state }
        return decision
    }

    /// Records an applied event into the per-pane state: appends its dedupe key
    /// (capacity-trimmed) and advances `lastAppliedTimestamp`. Shared by the
    /// state path and the rename path so both dedupe + order identically.
    func recordApplied(
        dedupeKey: String?,
        timestamp: Date?,
        now: Date,
        into state: inout RuntimeEventState
    ) {
        state.hasAppliedEvent = true
        if let dedupeKey {
            state.recentEventIDs.append(dedupeKey)
            if state.recentEventIDs.count > RuntimeEventState.recentEventIDCapacity {
                state.recentEventIDs.removeFirst(
                    state.recentEventIDs.count - RuntimeEventState.recentEventIDCapacity
                )
            }
        }
        advanceTimestampWatermark(timestamp, now: now, into: &state)
    }

    func advanceTimestampWatermark(
        _ timestamp: Date?,
        now: Date,
        into state: inout RuntimeEventState
    ) {
        guard let timestamp else { return }
        state.lastAppliedTimestamp = max(
            state.lastAppliedTimestamp ?? .distantPast,
            min(timestamp, now)
        )
    }

    func normalizedProviderSessionID(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func normalizedEventID(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Only two nonempty, different IDs prove a foreign session. Missing
    /// IDs leave the decision to the lifecycle checks.
    func idsProveAnotherSession(
        _ eventSessionID: String?,
        latched latchedSessionID: String?
    ) -> Bool {
        let eventID = normalizedProviderSessionID(eventSessionID)
        let latchedID = normalizedProviderSessionID(latchedSessionID)
        return eventID != nil && latchedID != nil && eventID != latchedID
    }

    mutating func remove(paneID: TerminalPane.ID) {
        stateByPaneID[paneID] = nil
    }

    mutating func prune(livePaneIDs: Set<TerminalPane.ID>) {
        stateByPaneID = stateByPaneID.filter { livePaneIDs.contains($0.key) }
    }
}
