import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

public struct BranchChangesTabReplacement: Equatable, Sendable {
    public let sessionID: TerminalSession.ID
    public let comparisonChanged: Bool
}

@MainActor
@Observable
public final class SessionStore {
    // Route derived-state repairs through `commit(_:now:)`. Structural edits
    // and `replaceState` rebuild the index. Unread, risk and remote membership
    // changes can commit incremental effects. Group renames, color changes,
    // active-pane selection, pin reordering, activity timestamps and shell
    // activity updates skip this repair.
    nonisolated public static let defaultAcknowledgementDwellNanoseconds: UInt64 = 500_000_000
    /// Shared window for the coarse `LiveTitleBox` publish and
    /// `liveTitleGeneration` bump in `tickLiveTitle` (ADR-0031).
    /// At 1 Hz, sidebar layout and projections avoid 10 Hz spinner churn while
    /// pane title bars retain their fine-grained animation channel.
    nonisolated public static let defaultLiveTitleGenerationInterval: TimeInterval = 1
    nonisolated public static let maxRecentlyClosed: Int = RecentlyClosedWorkspaceReducer.maxRecentlyClosed
    nonisolated public static let recentlyClosedTTL: TimeInterval = RecentlyClosedWorkspaceReducer.recentlyClosedTTL
    nonisolated public static let appendIndex: Int = .max
    nonisolated public static let shellActivityBusyDebounceInterval: TimeInterval = 0.25
    nonisolated public static let shellActivityIdleDebounceInterval: TimeInterval = 0.10

    package struct CompanionFocusRequest: Equatable {
        let token = UUID()
        package let sessionID: TerminalSession.ID
        package let tabID: DocumentPane.ID
    }

    package private(set) var companionFocusRequest: CompanionFocusRequest?
    /// Capture the outgoing view before the layout changes. A retained draft needs its tab selected.
    @ObservationIgnored package var beforeCompanionReturns: ((TerminalSession.ID, DocumentPane.ID) -> Bool)?

    @ObservationIgnored public var remoteCarrierCloseHandler: (([TerminalSessionID]) -> Void)?
    @ObservationIgnored var remoteCarrierSessionIDs: Set<TerminalSessionID> = []

    @ObservationIgnored private(set) var groupStorage: [SessionGroup]

    // Hand-written stand-in for what @Observable synthesizes for a stored
    // property, so that storage can also be written *without* publishing — see
    // `withSilentGroupMutation` below.
    // Same manual-conformance shape as `selectedSessionID`.
    //
    // `get` and `_modify` match the macro expansion. `set` deliberately does
    // NOT: the real macro guards the publish with `shouldNotifyObservers(old,
    // new)`, suppressing a same-value assignment, and this one always
    // publishes. That is safe only because both whole-array call sites
    // (`replaceState`, `updateShellActivity`) already know the value changed
    // before assigning — which makes the guard's O(tree) equality walk pure
    // waste here. **Obligation on any new whole-array assignment: gate it on
    // change yourself, or add the guard.**
    //
    // `_modify` is not optional here: without it Swift falls back to
    // get-modify-writeback, which adds a whole array-buffer copy to every
    // in-place mutation (`mutableGroups[i].sessions[j] = …`) at every call site.
    var mutableGroups: [SessionGroup] {
        get {
            access(keyPath: \.mutableGroups)
            return groupStorage
        }
        set {
            withMutation(keyPath: \.mutableGroups) {
                groupStorage = newValue
            }
            refreshLiveTitleBoxes()
        }
        _modify {
            access(keyPath: \.mutableGroups)
            _$observationRegistrar.willSet(self, keyPath: \.mutableGroups)
            defer {
                _$observationRegistrar.didSet(self, keyPath: \.mutableGroups)
                refreshLiveTitleBoxes()
            }
            yield &groupStorage
        }
    }

    /// Mutates group storage in place **without** publishing: no `access`, no
    /// `withMutation`, so no observer of `groups` is woken.
    ///
    /// Display-only OSC title writes keep storage current without scheduling a
    /// render on every spinner frame. Other readers see the new struct title on
    /// their next render. Also used for one-time color normalization during
    /// initialization or an already-published structural commit.
    ///
    /// The caller must guarantee no observer needs waking for the write it makes
    /// here. `withObservationTracking` cannot catch misuse: to the tracking
    /// machinery a silent write is indistinguishable from no write at all, so a
    /// misclassified publishing write surfaces as a frozen view rather than as a
    /// test failure.
    func withSilentGroupMutation<T>(_ body: (inout [SessionGroup]) -> T) -> T {
        body(&groupStorage)
    }

    /// Per-session live-title channels, created on demand by their consumers
    /// (the views / projections that must track a title tick) and pruned in
    /// `rebuildDerivedState`.
    @ObservationIgnored var liveTitles: [TerminalSession.ID: LiveTitleBox] = [:]

    /// Invalidates title-derived projections after a silent write. The counter
    /// is shared, but `tickLiveTitle` coalesces per session so one workspace's
    /// spinner cannot suppress another's only title change.
    ///
    /// The gate is leading-edge, without a timer or debounce task (ADR-0031).
    /// A final display-only write inside its session's window can leave the
    /// whole sidebar — row, search, and rotor together — on the previous title
    /// until another publish. Attention, unread, agent-state, structural, or
    /// selection changes can refresh projections; another session's generation
    /// bump also re-derives them. None guarantees a trailing flush.
    ///
    /// `onDisplayOnlyTitleWrite` schedules a debounced persistence save, but that
    /// path is gated by `restoreWorkspaces`. Render correctness must not depend
    /// on whether the user persists sessions.
    public internal(set) var liveTitleGeneration: Int = 0

    @ObservationIgnored let liveTitleGenerationInterval: TimeInterval
    /// Per-session leading-edge timestamps, pruned in `reconcileLiveTitleBoxes`.
    /// N spinning workspaces can bump N times per interval; a global stamp would
    /// let one spinner suppress unrelated workspaces' title changes.
    @ObservationIgnored var lastLiveTitleBumpBySessionID: [TerminalSession.ID: Date] = [:]

    /// Schedule persistence without waking the Scene body on every title tick.
    /// Silent writes bypass the groups observer, so a crash could otherwise lose
    /// all titles since the last unrelated mutation. `SessionPersistence.save`
    /// already debounces writes, and a clean quit flushes the latest snapshot.
    @ObservationIgnored public var onDisplayOnlyTitleWrite: (@MainActor () -> Void)?

    /// Ordered pin list for the sidebar's synthetic Pinned section. Membership
    /// = pinned, array order = display order. Sessions stay inside their
    /// origin group; this is a render-time projection input, never a move.
    ///
    /// Pinned wins over lifted, so every pin membership change is also a lifted
    /// membership change. Reconciling from the observer rather than from
    /// `togglePin` keeps that coupling structural — a future pin mutator cannot
    /// forget it.
    public internal(set) var pinnedSessionIDs: [TerminalSession.ID] = [] {
        didSet { reconcileLiftedSessionIDs() }
    }

    @ObservationIgnored var localAPITargets: [UUID: LocalAPITargetRecord] = [:]
    @ObservationIgnored var localAPITracking = false
    @ObservationIgnored var localAPIInstanceID: UUID?
    @ObservationIgnored var localAPIAttentionJournal: LocalAPIAttentionJournal?
    @ObservationIgnored var localAPIActiveAttention: [UUID: LocalAPIActiveAttention] = [:]

    /// Needs Attention excludes pinned sessions. Append new arrivals and keep
    /// repeat requests in place so rows never move under the user's pointer.
    /// Only `reconcileLiftedSessionIDs()` writes this list. Arrival order lasts
    /// for one run. Restore rebuilds it in group order from surviving requests.
    public internal(set) var liftedSessionIDs: [TerminalSession.ID] = []

    public var hasAttentionToDismiss: Bool {
        unreadNotificationTotal > 0 || !unansweredTurns.isEmpty
            || mutableGroups.contains { $0.sessions.contains { $0.needsAcknowledgement } }
    }
    /// First observed actionable episodes. Restored requests begin in traversal order.
    public internal(set) var actionableAgentPaneIDs: [UUID] = []

    /// Panes whose finished turn has gone unanswered long enough that the agent
    /// reported the user is away — Claude Code's `idle_prompt`, which fires once,
    /// 60s after a turn-end `Stop` nobody replied to.
    ///
    /// Deliberately NOT an `AttentionReason`. A reason projects to the peach
    /// `.needsAttention` for every user, opens the macOS notification channel,
    /// and makes `AgentPromptGate` treat the pane as unreceptive — none of which
    /// this signal wants. It only decides whether a row lifts, so it lives here,
    /// beside the lift state it feeds, and touches nothing else.
    ///
    /// Runtime-only, like `liftedSessionIDs` arrival order: a relaunch has no
    /// live agent to re-report idleness, so a restored workspace waits for its
    /// next real turn.
    ///
    /// Keyed by pane, VALUED by the provider session that went unanswered,
    /// because a pane is not one conversation. A nested same-kind agent — a
    /// `claude` invoked as a tool call inside a Claude Code pane — inherits the
    /// pane's event file and submits its own prompts through it. The reducer
    /// accepts those (its cross-provider guard only rejects a different
    /// `AgentKind`), so a pane-only mark would let the child's first prompt
    /// retract the parent's still-unanswered turn, permanently: `idle_prompt`
    /// fires at most once per turn.
    ///
    /// The value is optional because not every provider reports a session id.
    var unansweredTurns: [TerminalPane.ID: String?] = [:]

    /// Membership only — what the lift predicate needs. Hoist it into a local
    /// before any loop: this allocates a fresh `Set` per read.
    public var unansweredTurnPaneIDs: Set<TerminalPane.ID> { Set(unansweredTurns.keys) }

    /// Mirrored from `appearance.promote_workspaces_needing_input` by
    /// `SidebarView` — the section's only renderer — so the sidebar, the ⌘-jump
    /// order, and the Dock menu resolve the lifted set from one place. Off means
    /// `liftedSessionIDs` is always empty and no sticky is ever captured.
    ///
    /// Refreshes the sticky on write: the sidebar mirrors the setting on appear,
    /// so this is also what arms the sticky at launch, and toggling the setting
    /// off has to drop a sticky the section no longer renders.
    public var needsInputSectionEnabled: Bool = false {
        didSet {
            // Every other path that forcibly ends a "user is reading this row"
            // state cancels the dwell first; this one has to as well, or an
            // in-flight dwell fires against a section that no longer renders.
            acknowledgementCoordinator.cancel()
            refreshAttentionSticky()
        }
    }

    /// The workspace held in the Needs Attention section past the point it stopped
    /// needing input. Written synchronously by the `selectedSessionID` setter —
    /// a view-local `@State` written in `.onChange` would lag the body that
    /// reads it, demoting a just-clicked row for one render pass.
    /// Runtime-only; never persisted.
    public internal(set) var attentionStickySessionID: TerminalSession.ID?

    @ObservationIgnored lazy var localHostnames: Set<String> = LocalHostnames.resolve()
    @ObservationIgnored var index: SessionStoreIndex = .empty
    @ObservationIgnored var shellActivityReducer = ShellActivityReducer()
    @ObservationIgnored var runtimeEventReducer = AgentRuntimeEventReducer()
    @ObservationIgnored var daemonRecoveryTokens: [TerminalSession.ID: UUID] = [:]
    @ObservationIgnored let acknowledgementCoordinator: SelectionAcknowledgementCoordinator
    @ObservationIgnored private var isReplacingState = false
    @ObservationIgnored private(set) var storedSelectedSessionID: TerminalSession.ID?
    @ObservationIgnored private weak var storedUndoManager: UndoManager?

    @ObservationIgnored public var undoManager: UndoManager? {
        get { storedUndoManager }
        set {
            guard storedUndoManager !== newValue else { return }
            storedUndoManager?.removeAllActions(withTarget: self)
            storedUndoManager = newValue
        }
    }

    /// Identifies an app-owned compact terminal store. Its surfaces receive a
    /// shared shell marker, while each compact surface may add a more specific
    /// marker of its own. The app itself does not filter shell startup output.
    /// This is runtime-only because compact terminal sessions do not survive
    /// relaunch in v1.
    @ObservationIgnored public internal(set) var compactTerminalKind: CompactTerminalKind?

    public var groups: [SessionGroup] {
        mutableGroups
    }

    /// Advances even if successive selection changes coalesce into one view update.
    @ObservationIgnored public private(set) var selectionRevision: UInt64 = 0
    @ObservationIgnored package var localAPISelectionRevision: UInt64?

    // Same-value writes must keep notifying observers: clicking the already-
    // selected sidebar tile re-assigns the same ID, and that publication re-runs
    // the surface mount whose focus reclaim hands the terminal first responder.
    // The synthesized @Observable setter suppresses equal writes, so
    // this property uses explicit tracking around an ignored backing value.
    public var selectedSessionID: TerminalSession.ID? {
        get {
            access(keyPath: \.selectedSessionID)
            return storedSelectedSessionID
        }
        set {
            let changed = storedSelectedSessionID != newValue
            withMutation(keyPath: \.selectedSessionID) {
                storedSelectedSessionID = newValue
                if changed { selectionRevision &+= 1 }
            }
            guard changed, !isReplacingState else { return }
            // No `refreshAttentionSticky()` here on purpose: it is the first
            // statement of `scheduleAcknowledgementForSelectedSession()`, so the
            // sticky is still refreshed synchronously before this setter returns
            // and before any observer can re-render. Calling it here too would
            // repeat reconcile's O(sessions) walk on every selection change.
            scheduleAcknowledgementForSelectedSession()
        }
    }

    public internal(set) var unreadNotificationTotal: Int = 0
    public internal(set) var recentlyClosed: [RecentlyClosedWorkspace] = []
    public internal(set) var lastClosedTransient: RecentlyClosedWorkspace?

    public init(
        groups: [SessionGroup] = [],
        selectedSessionID: TerminalSession.ID? = nil,
        recentlyClosed: [RecentlyClosedWorkspace] = [],
        pinnedSessionIDs: [TerminalSession.ID] = [],
        acknowledgementDwellNanoseconds: UInt64 = SessionStore.defaultAcknowledgementDwellNanoseconds,
        liveTitleGenerationInterval: TimeInterval = SessionStore.defaultLiveTitleGenerationInterval
    ) {
        // Through storage, not the computed `mutableGroups`: its setter calls
        // `withMutation` on a not-yet-initialized `self`.
        self.groupStorage = groups
        self.storedSelectedSessionID = selectedSessionID ?? groups.first?.sessions.first?.id
        self.recentlyClosed = recentlyClosed
        self.liveTitleGenerationInterval = liveTitleGenerationInterval
        self.acknowledgementCoordinator = SelectionAcknowledgementCoordinator(
            dwellNanoseconds: acknowledgementDwellNanoseconds
        )
        // Assign before commit(needsFullRebuild) so pin prune validates restored
        // pins against the freshly built index rather than an empty one.
        self.pinnedSessionIDs = pinnedSessionIDs
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
    }

    public convenience init(restoring snapshot: SessionSnapshot) {
        let components = SessionRestoreReducer.restoredComponents(from: snapshot)
        self.init(
            groups: components.groups,
            selectedSessionID: components.selectedSessionID,
            recentlyClosed: components.recentlyClosed,
            pinnedSessionIDs: components.pinnedSessionIDs
        )
    }

    /// Replaces state from a sanitized snapshot, cancelling pending selection
    /// acknowledgements and clearing runtime-only state before rebuilding the
    /// derived caches. Restored notification counts start at zero.
    @discardableResult
    public func replaceState(
        restoring snapshot: SessionSnapshot
    ) -> SessionRestoreSanitizationSummary {
        let components = SessionRestoreReducer.restoredComponents(from: snapshot)

        // A bulk restore can reuse group/session IDs with different values, so
        // surviving undo registrations would "revert" the restored state to
        // pre-restore values. Registered history is only valid for the state
        // identity it was recorded against — drop it at this boundary.
        storedUndoManager?.removeAllActions(withTarget: self)
        acknowledgementCoordinator.cancel()
        isReplacingState = true
        defer { isReplacingState = false }
        // Same ID-reuse hazard as the undo registrations above, applied to the
        // live-title coalescing stamps. `reconcileLiveTitleBoxes` prunes this
        // map by surviving ID, so a restore that reuses an ID would hand the new
        // content the previous occupant's window: the restored pane's FIRST
        // title report would then be suppressed by a window the user's previous
        // session opened — and if it were that pane's only report, the sidebar
        // would name the workspace by its restored-at title indefinitely.
        //
        // Keep existing boxes so their observers survive the restore. The
        // `mutableGroups` write re-seeds them through `adopt`; only the coalescing
        // window starts a new lifetime.
        lastLiveTitleBumpBySessionID.removeAll()
        daemonRecoveryTokens.removeAll()
        actionableAgentPaneIDs = []
        mutableGroups = components.groups
        recentlyClosed = components.recentlyClosed
        // Both clears precede the `pinnedSessionIDs` write below, whose observer
        // reconciles the lifted list against the new `mutableGroups`: leaving them
        // after it would make the end state depend on the commit that follows
        // rather than on the clears themselves.
        //
        // "The user is mid-read of this row" is not state a bulk restore
        // inherits, and the ID-reuse hazard above applies: a surviving sticky
        // could lift a restored workspace that never needed input.
        attentionStickySessionID = nil
        // Same ID-reuse hazard: a surviving arrival order would seat restored
        // workspaces by when their pre-restore namesakes asked. The commit below
        // rebuilds it in group order.
        liftedSessionIDs = []
        // Same ID-reuse hazard as the sticky above: a surviving unanswered mark
        // could lift a restored workspace whose pane never went unanswered. The
        // live agent, if any, re-reports on its next idle prompt.
        unansweredTurns = [:]
        pinnedSessionIDs = components.pinnedSessionIDs
        lastClosedTransient = nil
        shellActivityReducer = ShellActivityReducer()
        runtimeEventReducer = AgentRuntimeEventReducer()
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(components.selectedSessionID)
            )
        )
        return components.sanitizationSummary
    }

    func requestCompanionFocus(for tabID: DocumentPane.ID, in session: TerminalSession) {
        guard selectedSessionID == session.id,
            session.layout.firstDocumentGroup?.companion?.tabID == tabID
        else { return }
        companionFocusRequest = CompanionFocusRequest(sessionID: session.id, tabID: tabID)
    }
}
