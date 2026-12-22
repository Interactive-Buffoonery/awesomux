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

    @ObservationIgnored private var groupStorage: [SessionGroup]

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
    // in-place mutation (`_groups[i].sessions[j] = …`) at every call site.
    var _groups: [SessionGroup] {
        get {
            access(keyPath: \._groups)
            return groupStorage
        }
        set {
            withMutation(keyPath: \._groups) {
                groupStorage = newValue
            }
            refreshLiveTitleBoxes()
        }
        _modify {
            access(keyPath: \._groups)
            _$observationRegistrar.willSet(self, keyPath: \._groups)
            defer {
                _$observationRegistrar.didSet(self, keyPath: \._groups)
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
    @ObservationIgnored private var liveTitles: [TerminalSession.ID: LiveTitleBox] = [:]

    /// The `LiveTitleBox` for `sessionID`, seeded from current storage so a
    /// restored pane renders its persisted title rather than sitting blank
    /// until its first OSC report.
    ///
    /// Reads storage directly rather than `session(id:)`: a view that only
    /// wants the box must not pick up a dependency on `groups` on the way in,
    /// which would hand back the per-tick invalidation this channel exists to
    /// remove.
    public func liveTitleBox(for sessionID: TerminalSession.ID) -> LiveTitleBox {
        if let existing = liveTitles[sessionID] {
            return existing
        }
        let box = LiveTitleBox()
        // A structural write can leave the index stale until `commit`.
        // Check the stored session's identity before seeding the box.
        if let session = storedSessionForLiveTitleBox(sessionID) {
            box.adopt(session)
        }
        liveTitles[sessionID] = box
        return box
    }

    /// Storage lookup for a live-title box, bounds- and identity-checked.
    ///
    /// `index` is repaired by `commit`, which runs *after* the write, so
    /// mid-structural-mutation the index can still name a removed session or a
    /// position that has shifted. `reconcileLiveTitleBoxes` corrects the boxes
    /// once the index is rebuilt; until then this returns nil rather than
    /// trapping or adopting a neighbour's title.
    private func storedSessionForLiveTitleBox(
        _ sessionID: TerminalSession.ID
    ) -> TerminalSession? {
        guard let position = index.positionsBySessionID[sessionID],
            groupStorage.indices.contains(position.groupIndex),
            groupStorage[position.groupIndex].sessions.indices.contains(position.sessionIndex)
        else {
            return nil
        }
        let session = groupStorage[position.groupIndex].sessions[position.sessionIndex]
        return session.id == sessionID ? session : nil
    }

    /// Runs a silent title write through one per-session coalescing gate
    /// (ADR-0031). Every report updates an existing box's fine channel for pane
    /// title bars. Only an elapsed window publishes the coarse mirror and bumps
    /// `liveTitleGeneration`, keeping sidebar rows and title-derived projections
    /// on the same snapshot.
    ///
    /// Sessions without a box still advance the generation because projections
    /// cover the whole roster. Only `liveTitleBox` creates boxes on demand.
    func tickLiveTitle(paneID: TerminalPane.ID, in session: TerminalSession, now: Date) {
        // Backwards-clock / non-finite-interval semantics live in the shared
        // check — see `liveTitleCoalescingWindowHasElapsed`.
        let windowHasElapsed = liveTitleCoalescingWindowHasElapsed(
            since: lastLiveTitleBumpBySessionID[session.id],
            now: now,
            interval: liveTitleGenerationInterval
        )
        if windowHasElapsed {
            // Stamp before publishing so a re-entrant write cannot earn the
            // same leading edge. The observable generation itself moves only
            // after the box below has published its complete coarse snapshot.
            lastLiveTitleBumpBySessionID[session.id] = now
        }
        if let box = liveTitles[session.id],
            let pane = session.layout.pane(id: paneID)
        {
            box.adoptPaneTitle(
                pane.id,
                title: pane.title,
                workspaceTitle: session.title,
                publishCoarseNow: windowHasElapsed
            )
        }
        if windowHasElapsed {
            // Last: a synchronous generation observer that resolves titles must
            // see the same coarse snapshot the resulting SwiftUI pass will use.
            liveTitleGeneration += 1
        }
    }

    /// Re-seeds live boxes on the publishing path, from `_groups`' `set` and
    /// `_modify`, so every writer refreshes the mirrors that shadow storage.
    /// The silent OSC path bypasses those accessors and uses `tickLiveTitle`.
    /// `adopt` is value-guarded, so unrelated mutations publish nothing.
    ///
    /// `storedSessionForLiveTitleBox` checks bounds and identity while the index
    /// awaits repair by `commit`; `reconcileLiveTitleBoxes` refreshes boxes
    /// afterward.
    ///
    /// Precondition: no `LiveTitleBox` observer mutates `_groups` synchronously
    /// inside `onChange`. `adopt` publishes while the enclosing write is on the
    /// stack: a re-entrant write could refresh a newer value, then be overwritten
    /// when the outer write resumes with its captured session. Production
    /// consumers are SwiftUI bodies that schedule a render. Deferring this
    /// refresh would let storage and its preferred mirror diverge.
    private func refreshLiveTitleBoxes() {
        guard !liveTitles.isEmpty else { return }
        for (sessionID, box) in liveTitles {
            guard let session = storedSessionForLiveTitleBox(sessionID) else { continue }
            box.adopt(session)
        }
    }

    /// Drops boxes for sessions that no longer exist and re-seeds the survivors
    /// from storage — a bulk restore can reuse a session ID with entirely
    /// different content, and a structural mutation can add or close panes.
    /// Called only from `rebuildDerivedState`, which every structural mutation
    /// already routes through, so no per-callsite cleanup can be missed.
    func reconcileLiveTitleBoxes() {
        // Same lifetime as the boxes, and pruned at the same choke point: the
        // coalescing timestamps are keyed by session ID, so without this a
        // long-lived window that opens and closes workspaces all day accumulates
        // one dead entry per closed workspace forever.
        if !lastLiveTitleBumpBySessionID.isEmpty {
            lastLiveTitleBumpBySessionID = lastLiveTitleBumpBySessionID.filter {
                index.positionsBySessionID[$0.key] != nil
            }
        }
        guard !liveTitles.isEmpty else { return }
        liveTitles = liveTitles.filter { index.positionsBySessionID[$0.key] != nil }
        refreshLiveTitleBoxes()
    }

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

    @ObservationIgnored private let liveTitleGenerationInterval: TimeInterval
    /// Per-session leading-edge timestamps, pruned in `reconcileLiveTitleBoxes`.
    /// N spinning workspaces can bump N times per interval; a global stamp would
    /// let one spinner suppress unrelated workspaces' title changes.
    @ObservationIgnored private var lastLiveTitleBumpBySessionID: [TerminalSession.ID: Date] = [:]

    /// One resolved sidebar title per roster session.
    ///
    /// Every name-bearing sidebar surface resolves from the same coarse mirror
    /// rather than fresher `groups` storage, so rows, search, and VoiceOver name
    /// the same workspace (ADR-0031). `displayTitle(overridingRawTitle:)` retains
    /// synthetic-title localization.
    ///
    /// Reads storage directly (like `liveTitleBox(for:)`), so a view that only
    /// wants the map does not pick up a `groups` dependency on the way in. For
    /// a session with no live box yet — one whose row has never rendered —
    /// `liveTitleBox(for:)` creates and seeds the box from storage, so the map
    /// says "coarse" and means "current storage" for unrendered sessions too.
    /// A box that genuinely holds nothing (created mid-structural-mutation,
    /// before any adopt — see `storedSessionForLiveTitleBox`) resolves to the
    /// session's own display title rather than the empty string.
    public func sidebarResolvedTitles(
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> [TerminalSession.ID: String] {
        var titles: [TerminalSession.ID: String] = [:]
        titles.reserveCapacity(index.positionsBySessionID.count)
        for group in groupStorage {
            for session in group.sessions {
                titles[session.id] = sidebarResolvedTitle(
                    for: session,
                    bundle: bundle,
                    locale: locale
                )
            }
        }
        return titles
    }

    /// Resolves one session without building the roster-wide title map.
    /// Action surfaces use this when they only need the selected workspace.
    public func sidebarResolvedTitle(
        for sessionID: TerminalSession.ID,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String? {
        guard let session = storedSessionForLiveTitleBox(sessionID) else { return nil }
        return sidebarResolvedTitle(for: session, bundle: bundle, locale: locale)
    }

    private func sidebarResolvedTitle(
        for session: TerminalSession,
        bundle: Bundle,
        locale: Locale
    ) -> String {
        let box = liveTitleBox(for: session.id)
        // The flag gates, so the title cannot be nil here; `?? ""` keeps the
        // override's non-optional contract that an empty coarse title is a
        // valid snapshot.
        return box.hasCoarseSnapshot
            ? session.displayTitle(
                bundle: bundle,
                locale: locale,
                overridingRawTitle: box.coarseWorkspaceTitle ?? ""
            )
            : session.displayTitle(bundle: bundle, locale: locale)
    }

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
            || _groups.contains { $0.sessions.contains { $0.needsAcknowledgement } }
    }
    /// First observed actionable episodes. Restored requests begin in traversal order.
    public internal(set) var actionableAgentPaneIDs: [UUID] = []

    func reconcileActionableAgentPaneIDs() {
        let current = AgentActivityRoster.actionablePaneIDs(sessions: _groups.flatMap(\.sessions))
        let membership = Set(current)
        var next = actionableAgentPaneIDs.filter { membership.contains($0) }
        let retained = Set(next)
        next.append(contentsOf: current.filter { !retained.contains($0) })
        if next != actionableAgentPaneIDs { actionableAgentPaneIDs = next }
    }

    /// Notification-only acknowledgment. Explicit requests remain owned by their provider.
    public func markPaneSeen(sessionID: TerminalSession.ID, paneID: UUID) {
        guard let owningSessionID = sessionIDContainingPane(paneID) else { return }
        recordOutputNotificationSeen(sessionID: owningSessionID, paneIDs: [paneID])
        guard let position = position(for: owningSessionID),
            let pane = _groups[position.groupIndex].sessions[position.sessionIndex].layout.pane(id: paneID),
            pane.canMarkSeen || unansweredTurns[paneID] != nil
        else { return }
        if selectedSessionID == owningSessionID,
            _groups[position.groupIndex].sessions[position.sessionIndex].activePaneID == paneID
        {
            acknowledgementCoordinator.cancel()
        }
        if attentionStickySessionID == owningSessionID { attentionStickySessionID = nil }
        clearUnansweredTurn(paneIDs: [paneID])
        let change = WorkspaceAttentionReducer.markPaneSeen(
            &_groups[position.groupIndex].sessions[position.sessionIndex], paneID: paneID
        )
        commit(WorkspaceMutationEffect(unreadChange: change))
    }

    /// Dismiss a nonblocking reminder, never an explicit request or a provider permission.
    public func dismissAgentAttentionReminder(paneID: UUID) {
        guard let sessionID = sessionIDContainingPane(paneID), let position = position(for: sessionID),
            let pane = _groups[position.groupIndex].sessions[position.sessionIndex].layout.pane(id: paneID),
            pane.attentionReason?.awaitsExplicitAnswer != true
        else { return }
        if selectedSessionID == sessionID,
            _groups[position.groupIndex].sessions[position.sessionIndex].activePaneID == paneID
        {
            acknowledgementCoordinator.cancel()
        }
        if attentionStickySessionID == sessionID { attentionStickySessionID = nil }
        let change = WorkspaceAttentionReducer.acknowledgePane(
            &_groups[position.groupIndex].sessions[position.sessionIndex], paneID: paneID
        )
        clearUnansweredTurn(paneIDs: [paneID])
        commit(WorkspaceMutationEffect(unreadChange: change))
    }

    public func canMarkWorkspaceSeen(id: TerminalSession.ID) -> Bool {
        guard let session = session(id: id) else { return false }
        return session.panes.contains { $0.canMarkSeen || unansweredTurns[$0.id] != nil }
    }

    public func markWorkspaceSeen(id: TerminalSession.ID) {
        guard let position = position(for: id) else { return }
        let session = _groups[position.groupIndex].sessions[position.sessionIndex]
        recordOutputNotificationSeen(sessionID: id, paneIDs: Set(session.panes.map(\.id)))
        let panes = session.panes.filter { $0.canMarkSeen || unansweredTurns[$0.id] != nil }
        guard !panes.isEmpty else { return }
        if selectedSessionID == id { acknowledgementCoordinator.cancel() }
        if attentionStickySessionID == id { attentionStickySessionID = nil }
        clearUnansweredTurn(paneIDs: panes.map(\.id))
        for pane in panes {
            _ = WorkspaceAttentionReducer.markPaneSeen(
                &_groups[position.groupIndex].sessions[position.sessionIndex], paneID: pane.id
            )
        }
        commit(
            WorkspaceMutationEffect(
                unreadChange: WorkspaceAttentionReducer.UnreadChange(
                    oldCount: session.unreadNotificationCount,
                    newCount: _groups[position.groupIndex].sessions[position.sessionIndex].unreadNotificationCount
                )))
    }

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
    @ObservationIgnored private var storedSelectedSessionID: TerminalSession.ID?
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
        _groups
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

    /// Releasing the previous sticky here is what lets an acknowledged workspace
    /// fall back to its group once the user navigates away.
    ///
    /// Called from `scheduleAcknowledgementForSelectedSession()`, the choke point
    /// every dwell-arming path routes through — including the `selectedSessionID`
    /// setter, which reaches it synchronously rather than calling here itself. A
    /// workspace can become needy while already selected, so selection changes
    /// alone would not cover every case where a dwell is about to acknowledge a
    /// row the user is reading.
    func refreshAttentionSticky() {
        guard needsInputSectionEnabled,
            let selected = storedSelectedSessionID,
            !pinnedSessionIDs.contains(selected),
            let session = session(id: selected),
            session.effectiveChromeState == .needsAttention
        else {
            // @Observable publishes even a nil→nil write, and this runs on every
            // dwell arm — invalidating every sidebar row for a no-op.
            if attentionStickySessionID != nil {
                attentionStickySessionID = nil
            }
            reconcileLiftedSessionIDs()
            return
        }
        // Same publish hazard as the nil branch above: a selected, needy
        // workspace re-arms the dwell on every setActivePane / focusPane /
        // window-key change, republishing an identical sticky.
        if attentionStickySessionID != selected {
            attentionStickySessionID = selected
        }
        reconcileLiftedSessionIDs()
    }

    /// Records or retracts a pane's unanswered-turn mark from a runtime event
    /// the reducer already accepted, and reconciles when membership moved.
    ///
    /// Claude retraction is deliberately narrow. `.promptSubmit` means a prompt
    /// was actually submitted into this pane — the one phase that proves the turn
    /// got answered, whether the user typed it or `amx send` injected it. Tool
    /// phases are excluded for Claude on purpose: subagent tool calls inherit the pane's
    /// event file, and `AgentRuntimeEventReducer` measured a background
    /// `.toolStart` landing after turn-end at 11 of 32 turn-ends in a real trace.
    /// Clearing on those would drop the row out of Needs Attention a third of the
    /// time while the agent is still genuinely waiting.
    func updateUnansweredTurn(paneID: TerminalPane.ID, event: AgentRuntimeEvent) {
        let before = unansweredTurns
        let lifecycleEnded = runtimeEventReducer.stateByPaneID[paneID]?.lifecycle.isEnded == true
        switch event.phase {
        case .notification where event.assertsWaitingExecutionState && !lifecycleEnded:
            // Claude Code's delayed idle prompt reports an unanswered turn.
            unansweredTurns[paneID] = event.providerSessionID
        case .stop where event.source == .codex && event.assertsWaitingExecutionState && !lifecycleEnded:
            // Codex has no delayed idle prompt, so its completed turn is the signal.
            unansweredTurns[paneID] = event.providerSessionID
        case .toolStart where event.source == .codex:
            // Codex can continue after Stop without a new prompt; follow its working state.
            guard retracts(event, markedFor: paneID) else { return }
            unansweredTurns.removeValue(forKey: paneID)
        case .promptSubmit, .sessionEnd:
            guard retracts(event, markedFor: paneID) else { return }
            unansweredTurns.removeValue(forKey: paneID)
        default:
            return
        }
        guard unansweredTurns.keys != before.keys else { return }
        reconcileLiftedSessionIDs()
    }

    /// Whether an end-of-conversation event belongs to the session that actually
    /// went unanswered.
    ///
    /// Conservative in the direction that matters. Only a PROVEN mismatch — both
    /// sides carrying an id, and disagreeing — refuses to retract, because that
    /// is the one shape a nested child produces. An absent id on either side
    /// retracts as before: providers that report no id at all would otherwise
    /// strand every row they ever lift, which is a worse failure than the
    /// narrow one this guards.
    private func retracts(_ event: AgentRuntimeEvent, markedFor paneID: TerminalPane.ID) -> Bool {
        guard let marked = unansweredTurns[paneID] ?? nil,
            let reported = event.providerSessionID
        else {
            return true
        }
        return marked.caseInsensitiveCompare(reported) == .orderedSame
    }

    /// Drops a pane's unanswered mark and reconciles. Used by the acknowledge
    /// paths, so ⌘⇧K silences a lifted row the same way it silences an attention
    /// reason — otherwise the one escape hatch the section documents would not
    /// reach rows lifted by this signal.
    func clearUnansweredTurn(paneIDs: some Sequence<TerminalPane.ID>) {
        let before = unansweredTurns.count
        for paneID in paneIDs {
            unansweredTurns.removeValue(forKey: paneID)
        }
        guard unansweredTurns.count != before else { return }
        reconcileLiftedSessionIDs()
    }

    /// Sole writer of `liftedSessionIDs`. Every input the lift predicate reads
    /// has a call site that covers it — `commit(_:now:)` for `_groups`,
    /// `refreshAttentionSticky()` for the sticky, and `pinnedSessionIDs`'
    /// observer for pins — but that is coverage per kind of input, not an
    /// invocation count: a selection-changing `commit` reconciles twice (once
    /// from `commit`, once via the sticky refresh the selection cascade reaches).
    /// Keep it cheap and idempotent rather than trying to make it run exactly
    /// once; `commit`'s own call is load-bearing for commits that re-set the
    /// same selection, where the setter cascade never fires.
    ///
    /// Order is the whole point. IDs already listed keep their slots, so a
    /// workspace whose unread goes 1 → 2 does not jump the queue and a new
    /// arrival can never insert above a row the user is about to click.
    /// Newcomers append in group order, which keeps a batch deterministic.
    func reconcileLiftedSessionIDs() {
        guard needsInputSectionEnabled else {
            if !liftedSessionIDs.isEmpty {
                liftedSessionIDs = []
            }
            return
        }
        let pinned = Set(pinnedSessionIDs)
        let sticky = attentionStickySessionID
        // Hoisted: the property builds a fresh `Set` on every read, and this
        // loop runs once per session on a path that fires on every commit.
        let unanswered = unansweredTurnPaneIDs
        var arrivals: [TerminalSession.ID] = []
        var arrivalSet: Set<TerminalSession.ID> = []
        for group in _groups {
            for session in group.sessions
            where !pinned.contains(session.id)
                && SidebarAttentionProjection.isLifted(
                    session,
                    stickySessionID: sticky,
                    unansweredTurnPaneIDs: unanswered
                )
            {
                arrivals.append(session.id)
                arrivalSet.insert(session.id)
            }
        }
        // Drops IDs that were acknowledged, closed, or pinned; the filter also
        // preserves the surviving IDs' relative order for free.
        var next = liftedSessionIDs.filter { arrivalSet.contains($0) }
        let held = Set(next)
        next.append(contentsOf: arrivals.lazy.filter { !held.contains($0) })
        // @Observable publishes on every set, and this runs on every commit.
        guard next != liftedSessionIDs else { return }
        liftedSessionIDs = next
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
        // Through storage, not the computed `_groups`: its setter calls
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

    private func registerUndo(
        actionName: String,
        handler: @escaping (SessionStore) -> Void
    ) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            handler(target)
        }
        undoManager.setActionName(actionName)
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
        // `_groups` write re-seeds them through `adopt`; only the coalescing
        // window starts a new lifetime.
        lastLiveTitleBumpBySessionID.removeAll()
        daemonRecoveryTokens.removeAll()
        actionableAgentPaneIDs = []
        _groups = components.groups
        recentlyClosed = components.recentlyClosed
        // Both clears precede the `pinnedSessionIDs` write below, whose observer
        // reconciles the lifted list against the new `_groups`: leaving them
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

    public static func restore(
        from snapshot: SessionSnapshot
    ) -> (store: SessionStore, sanitizationSummary: SessionRestoreSanitizationSummary) {
        let components = SessionRestoreReducer.restoredComponents(from: snapshot)
        let store = SessionStore(
            groups: components.groups,
            selectedSessionID: components.selectedSessionID,
            recentlyClosed: components.recentlyClosed,
            pinnedSessionIDs: components.pinnedSessionIDs
        )
        return (store, components.sanitizationSummary)
    }

    public var selectedSession: TerminalSession? {
        guard let selectedSessionID else { return nil }
        return session(id: selectedSessionID)
    }

    public func session(id: TerminalSession.ID) -> TerminalSession? {
        guard let position = index.positionsBySessionID[id] else {
            return nil
        }
        return _groups[position.groupIndex].sessions[position.sessionIndex]
    }

    /// The workspace that owns `paneID` right now, wherever it has been moved to.
    ///
    /// A pane keeps its id when "Move Pane to New Workspace" rehomes it, so any
    /// deferred work holding a pane id from earlier has to re-resolve the owner
    /// rather than trust the workspace it started in — otherwise a live moved
    /// pane reads as a closed one.
    public func sessionIDContainingPane(_ paneID: TerminalPane.ID) -> TerminalSession.ID? {
        _groups.lazy.flatMap(\.sessions).first { $0.layout.pane(id: paneID) != nil }?.id
    }

    /// Whether any workspace still holds this document tab. Deferred work that
    /// captured a tab id has to re-resolve it the same way `sessionIDContainingPane`
    /// re-resolves a pane: the tab can be closed, and so can the workspace under it.
    public func containsDocumentTab(_ tabID: DocumentPane.ID) -> Bool {
        sessionIDContainingDocumentTab(tabID) != nil
    }

    /// The workspace that owns `tabID` right now. Deferred document work must
    /// re-resolve this because the tab or its whole workspace may have closed.
    public func sessionIDContainingDocumentTab(_ tabID: DocumentPane.ID) -> TerminalSession.ID? {
        _groups.lazy.flatMap(\.sessions).first {
            $0.layout.firstDocumentGroup?.tab(id: tabID) != nil
        }?.id
    }

    /// Sessions currently at risk of losing work on quit. Durable-risk sessions
    /// are cached; freshness-candidate sessions are time-filtered live against
    /// `now` since their risk can lapse purely from elapsed time.
    ///
    /// NOT safe to read reactively from a SwiftUI `body`: this mostly reads
    /// `@ObservationIgnored index`, so a safe->risk transition where the
    /// freshness-candidate set stays empty touches no `@Observable`-tracked
    /// property. Current callers are imperative AppKit quit-lifecycle reads
    /// (`applicationShouldTerminate`); if a reactive SwiftUI consumer is ever
    /// added, mirror the count into an observed stored property first, the way
    /// `unreadNotificationTotal` already is.
    public var sessionsAtRiskOnQuit: [TerminalSession] {
        sessionsAtRiskOnQuit(at: Date())
    }

    /// Sessions that would lose work if CLOSED (destroyed) right now. Unlike
    /// `sessionsAtRiskOnQuit`, bridged panes are NOT authoritatively safe —
    /// a close kills their daemon session too. Uncached direct evaluation:
    /// callers are small single-session stores (the compact terminals), not
    /// the per-keystroke quit-gate path the quit cache exists for.
    public func sessionsAtRiskOnClose(at now: Date = Date()) -> [TerminalSession] {
        _groups.lazy.flatMap(\.sessions).filter { $0.isCloseRisk(at: now) }
    }

    func sessionsAtRiskOnQuit(at now: Date) -> [TerminalSession] {
        guard hasUniqueSessionIDs else {
            // The ID-keyed cache can't distinguish WHICH duplicate-ID occurrence
            // is actually at risk (`position(for:)` always resolves to the first
            // one) — fall back to evaluating every session value directly, same
            // as before this cache existed, rather than risk under-reporting
            // quit risk for a session that's merely a duplicate.
            return _groups.lazy.flatMap(\.sessions).filter { $0.isQuitRisk(at: now) }
        }
        let freshRiskIDs = freshnessCandidateSessionIDsCurrentlyAtRisk(at: now)
        // Walk `_groups` in order (not the sets) to preserve existing workspace-order determinism.
        return _groups.lazy.flatMap(\.sessions).filter {
            index.durableAtRiskSessionIDs.contains($0.id) || freshRiskIDs.contains($0.id)
        }
    }

    public var sessionsAtRiskOnQuitCount: Int {
        sessionsAtRiskOnQuitCount(at: Date())
    }

    func sessionsAtRiskOnQuitCount(at now: Date) -> Int {
        guard hasUniqueSessionIDs else {
            return _groups.lazy.flatMap(\.sessions).reduce(0) { $0 + ($1.isQuitRisk(at: now) ? 1 : 0) }
        }
        return index.durableAtRiskSessionIDs.count + freshnessCandidateSessionIDsCurrentlyAtRisk(at: now).count
    }

    /// Cheap O(session count) uniqueness check, NOT gated behind DEBUG — unlike
    /// the assertion below, this gates real RELEASE-mode behavior. Duplicate
    /// session IDs are a tolerated anomaly elsewhere in this store (see
    /// `unreadNotificationTotal`'s first-occurrence-wins handling), but for a
    /// value whose entire purpose is warning before data loss, "possibly wrong"
    /// isn't an acceptable degradation — only the brute-force fallback is.
    private var hasUniqueSessionIDs: Bool {
        let allIDs = _groups.flatMap { $0.sessions.map(\.id) }
        return Set(allIDs).count == allIDs.count
    }

    /// Filters `freshnessCandidateSessionIDs` down to sessions still within the
    /// staleness window at `now`. Reuses `TerminalPane.isQuitRisk` directly rather
    /// than re-deriving the freshness condition, so this can never drift from
    /// `QuitRiskPolicy`.
    ///
    /// O(candidate sessions), bounded by concurrent in-flight non-shell agents
    /// rather than total session count.
    private func freshnessCandidateSessionIDsCurrentlyAtRisk(at now: Date) -> Set<TerminalSession.ID> {
        index.freshnessCandidateSessionIDs.filter { sessionID in
            guard let position = position(for: sessionID) else { return false }
            return _groups[position.groupIndex].sessions[position.sessionIndex]
                .panes.contains { $0.isQuitRisk(at: now) }
        }
    }

    #if DEBUG
        /// Verifies the cached quit-risk sets agree with a brute-force recompute
        /// using the SAME `now` on both sides, so this can't spuriously fail near
        /// the 60s staleness boundary. Skipped under duplicate session IDs:
        /// the cache resolves the first occurrence while the brute-force walk
        /// evaluates every session value, so they are not comparable.
        func assertQuitRiskCacheMatches(now: Date) {
            guard hasUniqueSessionIDs else { return }
            // Compare full ID sets, not just counts: a count-only comparison can
            // mask one stale false positive canceling out one stale false negative.
            let cachedIDs = Set(sessionsAtRiskOnQuit(at: now).map(\.id))
            let bruteForceIDs = Set(
                _groups.lazy.flatMap(\.sessions).filter { $0.isQuitRisk(at: now) }.map(\.id)
            )
            assert(cachedIDs == bruteForceIDs, "sessionsAtRiskOnQuitCount cache drift detected")
        }
    #endif

    /// Coalesces activity-stamp writes so ~0.5s samples do not invalidate the
    /// sidebar through the observed model. The stamp keeps a same-state agent
    /// from aging past `TerminalPane.staleAgentActivityThreshold` (60s).
    /// Coarsening can make quit-risk staleness fire up to this interval early.
    ///
    /// Nonisolated so `WorkspaceAttentionReducer.updatePane` can share the same
    /// heartbeat interval without actor-isolated state.
    nonisolated static let agentActivityFreshnessCoarsening: TimeInterval = 10

    /// Deliberately does NOT call `reclassifyRiskMembership` — only bumps
    /// `lastAgentStateChangeAt`, which quit-risk classification doesn't read
    /// (see `SessionStoreIndex.classifySessionRisk`).
    ///
    /// State-agnostic: `isQuitRisk` / `classifySessionRisk` decide whether a
    /// pane's state is eligible. This only records whether its activity is fresh.
    public func markAgentActivityObserved(
        id: TerminalSession.ID,
        paneID: TerminalPane.ID? = nil
    ) {
        guard let position = position(for: id),
            let targetPaneID = resolvedPaneID(sessionID: id, paneID: paneID)
        else {
            return
        }
        let now = Date()
        // Resolve the pane up front and bail if it's gone (a close-vs-sample
        // race): otherwise the `mappingPanes` reassignment below fires
        // @Observable for a pane that no longer exists — a phantom no-op publish,
        // the exact thing this coarsening exists to avoid. Skip the mutation
        // entirely when the existing stamp is still fresh enough.
        guard
            let currentPane = _groups[position.groupIndex]
                .sessions[position.sessionIndex]
                .layout.pane(id: targetPaneID)
        else {
            return
        }
        if now.timeIntervalSince(currentPane.lastAgentStateChangeAt)
            < Self.agentActivityFreshnessCoarsening
        {
            return
        }
        _groups[position.groupIndex].sessions[position.sessionIndex].layout =
            _groups[position.groupIndex].sessions[position.sessionIndex].layout.mappingPanes { pane in
                guard pane.id == targetPaneID else { return pane }
                var pane = pane
                pane.lastAgentStateChangeAt = now
                return pane
            }
    }

    /// Pane-keyed quit-confirmation sync: a session-keyed sample could silently
    /// clear a sibling pane's flag. Single-pane construction stays in test support.
    public func updateTerminalQuitConfirmationRisks(
        _ snapshots: [TerminalQuitConfirmationSnapshot]
    ) {
        // `apply` walks every session (including ones absent from `snapshots`,
        // which it resets to safe), so the changed-session set it returns is the
        // only reliable way to know which sessions to reclassify.
        let changedSessionIDs = TerminalQuitConfirmationReducer.apply(
            risksByPaneID: TerminalQuitConfirmationReducer.risks(from: snapshots),
            promptObservedByPaneID: TerminalQuitConfirmationReducer.promptObserved(from: snapshots),
            livenessByPaneID: TerminalQuitConfirmationReducer.liveness(from: snapshots),
            sampledCommByPaneID: TerminalQuitConfirmationReducer.sampledComm(from: snapshots),
            to: &_groups
        )
        guard !changedSessionIDs.isEmpty else { return }
        commit(
            WorkspaceMutationEffect(riskSessionIDs: Set(changedSessionIDs)),
            now: Date()
        )
    }

    /// Pane-keyed shell-activity sync, through `ShellActivityReducer`'s per-pane
    /// prompt-seen trust gate. Single-pane construction stays in test support.
    @discardableResult
    public func updateShellActivity(
        _ snapshots: [ShellActivitySnapshot],
        now: Date = Date()
    ) -> Bool {
        // Run on a LOCAL copy so the reducer's `inout` doesn't fire @Observable:
        // passing `&_groups` directly copies back on return every call (even with
        // no change), re-rendering the whole sidebar on every idle shell sample.
        // Publish only when a pane's activity changed.
        var copy = _groups
        let result = shellActivityReducer.update(snapshots: snapshots, groups: &copy, now: now)
        if result.didChange {
            _groups = copy
        }
        return result.hasPendingDebounce
    }

    public func selectFirstSessionIfNeeded() {
        guard selectedSessionID == nil else { return }
        selectedSessionID = WorkspaceTreeReducer.firstSessionID(in: _groups)
    }

    public func snapshot() -> SessionSnapshot {
        // Filter at serialization time, not just at close/reopen/launch:
        // prune is otherwise lazy, and every debounced save would re-stamp
        // expired paths into backup history (ADR 0015).
        let cutoff = Date().addingTimeInterval(-Self.recentlyClosedTTL)
        return SessionSnapshot(
            groups: _groups,
            selectedSessionID: selectedSessionID,
            recentlyClosed: recentlyClosed.filter { $0.closedAt >= cutoff },
            pinnedSessionIDs: pinnedSessionIDs
        )
    }

    @discardableResult
    public func addSession(
        title: String? = nil,
        workingDirectory: String? = nil,
        agentKind: AgentKind = .shell,
        groupName: String = "awesoMux",
        executionPlan: PaneExecutionPlan? = nil,
        select: Bool = true
    ) -> TerminalSession.ID {
        let sessionID = WorkspaceTreeReducer.addSession(
            to: &_groups,
            selectedSession: selectedSession,
            title: title,
            workingDirectory: workingDirectory,
            agentKind: agentKind,
            groupName: groupName,
            executionPlan: executionPlan
        )
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: select ? .set(sessionID) : .unchanged
            )
        )
        return sessionID
    }

    public func insertSession(
        _ session: TerminalSession,
        groupName: String,
        select: Bool = true
    ) {
        WorkspaceTreeReducer.insertSession(
            session,
            into: &_groups,
            groupName: groupName
        )
        if select {
            commit(
                WorkspaceMutationEffect(
                    needsFullRebuild: true,
                    selection: .set(session.id)
                )
            )
        } else {
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }
    }

    @discardableResult
    public func addSSHSession(
        target: RemoteTarget,
        toGroupID groupID: SessionGroup.ID,
        sessionName: RemoteSessionName? = nil
    ) -> TerminalSession.ID? {
        let execution = Self.sshExecution(target: target, sessionName: sessionName)
        guard
            let sessionID = WorkspaceTreeReducer.addSession(
                to: &_groups,
                selectedSession: selectedSession,
                title: nil,
                workingDirectory: nil,
                groupID: groupID,
                executionPlan: .ssh(execution)
            )
        else { return nil }
        commit(WorkspaceMutationEffect(needsFullRebuild: true, selection: .set(sessionID)))
        return sessionID
    }

    @discardableResult
    public func addLocalSession(
        title: String?,
        workingDirectory: String,
        toGroupID groupID: SessionGroup.ID
    ) -> TerminalSession.ID? {
        guard
            let sessionID = WorkspaceTreeReducer.addSession(
                to: &_groups,
                selectedSession: selectedSession,
                title: title,
                workingDirectory: workingDirectory,
                groupID: groupID,
                executionPlan: .local
            )
        else { return nil }
        commit(WorkspaceMutationEffect(needsFullRebuild: true, selection: .set(sessionID)))
        return sessionID
    }

    @discardableResult
    public func addWorkspaceGroup(
        named rawGroupName: String,
        workingDirectory: String? = nil,
        agentKind: AgentKind = .shell
    ) -> TerminalSession.ID? {
        guard
            let sessionID = WorkspaceTreeReducer.addWorkspaceGroup(
                to: &_groups,
                selectedSession: selectedSession,
                named: rawGroupName,
                workingDirectory: workingDirectory,
                agentKind: agentKind
            )
        else {
            return nil
        }
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(sessionID)
            )
        )
        return sessionID
    }

    public func containsGroup(named rawGroupName: String) -> Bool {
        WorkspaceTreeReducer.containsGroup(in: _groups, named: rawGroupName)
    }

    @discardableResult
    public func renameGroup(id groupID: SessionGroup.ID, to rawGroupName: String) -> Bool {
        guard let previousName = _groups.first(where: { $0.id == groupID })?.name else {
            return false
        }
        // No commit: name change doesn't affect positions, panes,
        // unread, risk, or pins — no derived-cache repair.
        guard WorkspaceTreeReducer.renameGroup(in: &_groups, id: groupID, to: rawGroupName) else {
            return false
        }
        guard _groups.first(where: { $0.id == groupID })?.name != previousName else {
            return true
        }
        registerUndo(
            actionName: String(
                localized: "Rename Group",
                comment: "Undo action for renaming a workspace group."
            )
        ) { target in
            target.renameGroup(id: groupID, to: previousName)
        }
        return true
    }

    @discardableResult
    public func setGroupColor(
        id groupID: SessionGroup.ID,
        color: WorkspaceGroupColor?
    ) -> Bool {
        guard let group = _groups.first(where: { $0.id == groupID }) else {
            return false
        }
        let previousColor = group.color
        // Non-structural: color change doesn't affect positions, panes, or unread.
        guard WorkspaceTreeReducer.setGroupColor(in: &_groups, id: groupID, color: color) else {
            return false
        }
        guard _groups.first(where: { $0.id == groupID })?.color != previousColor else {
            return true
        }
        registerUndo(
            actionName: String(
                localized: "Set Group Color",
                comment: "Undo action for changing a workspace group color."
            )
        ) { target in
            target.setGroupColor(id: groupID, color: previousColor)
        }
        return true
    }

    /// Create a group whose default and seed pane use `target`.
    /// Mirrors `addWorkspaceGroup`.
    @discardableResult
    public func createRemoteWorkspaceGroup(
        named rawGroupName: String,
        target: RemoteTarget
    ) -> TerminalSession.ID? {
        let seeded = WorkspaceTreeReducer.addWorkspaceGroup(
            to: &_groups,
            selectedSession: selectedSession,
            named: rawGroupName,
            workingDirectory: nil,
            agentKind: .shell,
            remote: target
        )
        guard let seeded else { return nil }
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(seeded)
            )
        )
        return seeded
    }

    /// The active pane's declared SSH target, if any. Read-only — no publish.
    /// Used by the bridge spawn path to decide ssh-vs-local-shell.
    public func remoteTarget(forSessionID id: TerminalSession.ID) -> RemoteTarget? {
        guard let position = position(for: id) else { return nil }
        let session = _groups[position.groupIndex].sessions[position.sessionIndex]
        return session.activePane?.executionPlan.remoteTarget
    }

    /// Legacy active-pane acknowledgment used by selection dwell.
    /// Explicit notification-only controls use markPaneSeen/markWorkspaceSeen instead.
    /// Passive dwell preserves both the sticky location and unanswered-turn reminders.
    /// Clear All Notifications remains the deliberate all-workspace dismissal.
    public func acknowledgeSession(
        id: TerminalSession.ID,
        releasesAttentionSticky: Bool = true,
        answersUnansweredTurn: Bool = true
    ) {
        guard let position = position(for: id) else { return }
        if id == selectedSessionID {
            acknowledgementCoordinator.cancel()
        }
        if releasesAttentionSticky, attentionStickySessionID == id {
            attentionStickySessionID = nil
        }
        let activePaneID = _groups[position.groupIndex]
            .sessions[position.sessionIndex].activePaneID
        let change = WorkspaceAttentionReducer.acknowledgePane(
            &_groups[position.groupIndex].sessions[position.sessionIndex],
            paneID: activePaneID
        )
        // Reading a finished turn is not answering it. The dwell guard checks
        // `attentionReason`, but an idle prompt deliberately sets none, so this
        // independent signal needs its own guard. `idle_prompt` fires at most
        // once per turn: a passive clear would retire it permanently.
        // Pane navigation does not call this API; arrival is not an answer.
        if answersUnansweredTurn {
            clearUnansweredTurn(paneIDs: [activePaneID])
        }
        commit(WorkspaceMutationEffect(unreadChange: change))
    }

    /// Legacy deliberate attention dismissal for every pane in one workspace.
    /// The notification-only ⌘⇧K action uses `markWorkspaceSeen` instead.
    /// Distinct from `acknowledgeSession` (active pane only) and
    /// `acknowledgeAllSessions` (every workspace).
    public func acknowledgeAllPanes(in id: TerminalSession.ID) {
        guard let position = position(for: id) else { return }
        if id == selectedSessionID {
            acknowledgementCoordinator.cancel()
        }
        if attentionStickySessionID == id {
            attentionStickySessionID = nil
        }
        let change = WorkspaceAttentionReducer.acknowledgeAllPanes(
            in: &_groups[position.groupIndex].sessions[position.sessionIndex]
        )
        clearUnansweredTurn(
            paneIDs: _groups[position.groupIndex].sessions[position.sessionIndex].panes.map(\.id)
        )
        commit(WorkspaceMutationEffect(unreadChange: change))
    }

    public func acknowledgeAllSessions() {
        acknowledgementCoordinator.cancel()
        attentionStickySessionID = nil
        // The widest acknowledge sweep has to reach the widest silence. The
        // full rebuild below only prunes marks whose pane is GONE, so without
        // this every live marked pane stays lifted after "acknowledge
        // everything" — the one action that promises an empty section.
        unansweredTurns.removeAll()
        WorkspaceAttentionReducer.acknowledgeAllSessions(in: &_groups)
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
    }

    /// Who initiated a session/pane close — threaded through to the
    /// recently-closed persistence gate below. `.user` is the default so
    /// every existing explicit close path (⌘W, ⇧⌘W, palette, group close,
    /// sidebar) keeps persisting without having to name itself; only the
    /// shell-exit auto-close path passes `.processExit` explicitly.
    public enum CloseOrigin: Sendable {
        case user
        case processExit
    }

    /// Removes a workspace from `groups` and pushes a snapshot of it onto
    /// `recentlyClosed` so ⌘+⇧+T (Reopen Closed Workspace) can resurrect it.
    ///
    /// **Capture-on-close invariant:** This is the single point
    /// at which a workspace is removed from `groups`. Explicit UI close
    /// gestures (⌘+⇧+W, sidebar context menu, sidebar close button, and
    /// single-pane ⌘W — `closeActivePane` routes that case through
    /// `closeWorkspace(_:)` too, see ADR-0002's amendment) funnel through
    /// `closeWorkspace(_:)` in `AwesoMuxApp`, which calls this method.
    /// Last-pane terminal process exit reaches this method via
    /// `closePane(id:in:)` so ⌘+⇧+T can resurrect that workspace too.
    ///
    /// Adjacent paths that do NOT reach here, by design:
    /// - **Explicit Restart Shell command** recycles the active pane's
    ///   shell in place via `recycleActivePane`. The workspace stays in
    ///   `groups` and is therefore NOT pushed to `recentlyClosed`.
    ///
    /// If a future refactor adds another removal path (e.g. group teardown
    /// with active sessions), it MUST push to `recentlyClosed` first or the
    /// reopen feature silently degrades. Capture is the default, not
    /// unconditional: see the permanent-clear exception below.
    ///
    /// Permanent clear passes `captureRecentlyClosed: false` — the
    /// same single removal point, deliberately without capture, so the
    /// workspace is unrecoverable by design. The caller owns daemon teardown;
    /// a live workspace never has a row in either reopen tier (reopen drains
    /// its entry before restoring the session), so skipping capture is the
    /// whole "remove from the buffer" story.
    ///
    /// **Persistence-gate origin rule:** a deliberate user close always
    /// persists to the durable `recentlyClosed` list, even a "boring"
    /// plain-shell/~-cwd/untitled workspace — the quality gate
    /// (`isWorthRecording`) exists to keep noisy shell-exit AUTO-closes out
    /// of the list, not to filter closes the user asked for. `origin` is
    /// `.user` unless the caller is the process-exit auto-close path.
    public func closeSession(
        id: TerminalSession.ID,
        now: Date = Date(),
        captureRecentlyClosed: Bool = true,
        origin: CloseOrigin = .user
    ) {
        guard let position = position(for: id) else { return }
        daemonRecoveryTokens[id] = nil

        let session = _groups[position.groupIndex].sessions[position.sessionIndex]
        let group = _groups[position.groupIndex]
        if captureRecentlyClosed {
            let capture = RecentlyClosedWorkspaceReducer.captureDecision(
                session: session,
                group: group,
                indexInGroup: position.sessionIndex,
                now: now
            )
            lastClosedTransient = capture.entry
            if origin == .user || capture.shouldPersist {
                recordRecentlyClosed(capture.entry, now: now)
            }
        }

        let selectedReplacementID =
            selectedSessionID == id
            ? WorkspaceTreeReducer.replacementSelectionAfterClosingSession(
                in: _groups,
                at: position
            )
            : selectedSessionID

        for paneID in session.layout.paneIDs {
            runtimeEventReducer.remove(paneID: paneID)
            shellActivityReducer.removePromptSeen(paneID: paneID)
            shellActivityReducer.removeDebounce(paneID: paneID)
        }
        _groups[position.groupIndex].sessions.remove(at: position.sessionIndex)
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(selectedReplacementID)
            ),
            now: now
        )
    }

    /// Retract any reopen entry captured for `sessionID` from both tiers.
    ///
    /// Backs permanent clear's race with a self-closing workspace:
    /// if the last pane's process exits while the clear-confirm dialog is up,
    /// the exit path soft-closes the session through `closeSession` and
    /// captures a reopen entry — coexisting with a confirmed "can't be
    /// reopened" promise. At most one entry per tier matches a sessionID (reopen
    /// drains before restore), so forget-by-sessionID clears the whole match.
    public func forgetRecentlyClosed(sessionID: TerminalSession.ID) {
        if lastClosedTransient?.sessionID == sessionID {
            lastClosedTransient = nil
        }
        recentlyClosed.removeAll { $0.sessionID == sessionID }
    }

    public var canReopenClosedWorkspace: Bool {
        canReopenClosedWorkspace(now: Date())
    }

    public func canReopenClosedWorkspace(now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-Self.recentlyClosedTTL)
        return (lastClosedTransient?.closedAt ?? .distantPast) >= cutoff
            || recentlyClosed.contains { $0.closedAt >= cutoff }
    }

    @discardableResult
    public func reopenMostRecentlyClosed(now: Date = Date()) -> TerminalSession.ID? {
        let reopenedID = RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
            in: &_groups,
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient,
            now: now
        )
        guard let reopenedID else {
            return nil
        }
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(reopenedID)
            ),
            now: now
        )
        return reopenedID
    }

    /// Reopen a specific recently-closed workspace (e.g. a Dock "Recent
    /// Workspaces" selection) rather than the most-recent one. The `entry`
    /// carries the snapshot to rebuild; the drained row is matched by identity
    /// fields `(sessionID, closedAt)`. Returns nil when the entry has already
    /// been reopened or aged out between the caller reading `recentWorkspaces`
    /// and this call.
    @discardableResult
    public func reopen(_ entry: RecentlyClosedWorkspace, now: Date = Date()) -> TerminalSession.ID? {
        let reopenedID = RecentlyClosedWorkspaceReducer.reopen(
            entry: entry,
            in: &_groups,
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient,
            now: now
        )
        guard let reopenedID else {
            return nil
        }
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(reopenedID)
            ),
            now: now
        )
        return reopenedID
    }

    /// The most recently closed workspaces for a chooser surface (the Dock
    /// "Recent Workspaces" submenu), newest first, TTL-pruned and capped. A
    /// read-only view: unlike `reopen`, it does not mutate the reopen tiers.
    /// Persisted tier only — the transient slot backs Cmd-Shift-T's immediate
    /// undo, not a durable recents list.
    public func recentWorkspaces(limit: Int = 5, now: Date = Date()) -> [RecentlyClosedWorkspace] {
        let cutoff = now.addingTimeInterval(-Self.recentlyClosedTTL)
        return Array(
            recentlyClosed
                .lazy
                .filter { $0.closedAt >= cutoff }
                .prefix(max(0, limit))
        )
    }

    /// Closes the group's workspaces through `closeSession` — keeping the
    /// capture-on-close invariant, selection fixup, and per-pane
    /// reducer cleanup in the single existing path — then attempts to
    /// remove the group. Returns whether the group was removed:
    /// `removeGroup` refuses a still-populated group. Closing the sole group
    /// is allowed and leaves an empty tree — the cold-launch state, which
    /// `SessionDetailView` renders as its first-launch empty state.
    ///
    /// `limitedTo` restricts the close to sessions the caller already
    /// confirmed with the user — a session that joined the group after
    /// confirmation survives, and its presence keeps the group alive via
    /// `removeGroup`'s emptiness guard. `nil` closes all current members.
    ///
    /// `closeSession` rebuilds derived state once per iteration; group
    /// sizes are small and reusing the single close path is worth it over
    /// a batched removal that would have to re-implement its invariants.
    @discardableResult
    public func closeGroup(
        id: SessionGroup.ID,
        limitedTo confirmedSessionIDs: [TerminalSession.ID]? = nil,
        now: Date = Date()
    ) -> Bool {
        guard let group = _groups.first(where: { $0.id == id }) else { return false }
        for sessionID in group.sessions.map(\.id)
        where confirmedSessionIDs?.contains(sessionID) ?? true {
            closeSession(id: sessionID, now: now)
        }
        return removeGroup(id: id)
    }

    /// Returns whether the group was actually removed — the reducer refuses
    /// non-empty groups, and callers announcing the outcome must not claim a
    /// removal that was silently refused.
    @discardableResult
    public func removeGroup(id: SessionGroup.ID) -> Bool {
        // Captured before the reducer runs: closing an EMPTY group takes
        // neither confirmation branch (nothing live to warn about), so undo is
        // the only recovery a mis-click has.
        guard let removedIndex = _groups.firstIndex(where: { $0.id == id }) else { return false }
        let removed = _groups[removedIndex]
        guard WorkspaceTreeReducer.removeGroup(in: &_groups, id: id) else { return false }
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        registerUndo(actionName: Self.closeGroupUndoActionName) { target in
            target.restoreRemovedGroup(removed, at: removedIndex)
        }
        return true
    }

    private static let closeGroupUndoActionName = String(
        localized: "Close Group",
        comment: "Undo action for closing a workspace group."
    )

    /// Undo inverse for `removeGroup`. Reinstates the removed VALUE, not a
    /// fresh group with the same name — `SessionGroup` also carries the color
    /// and the SSH creation default, and a rebuilt stand-in would silently drop
    /// both. `removeGroup` only ever removes an empty group, so there are no
    /// sessions to collide with on the way back in.
    ///
    /// Workspaces closed by `closeGroup` are NOT part of this — they
    /// leave through `closeSession`, whose recovery path is Reopen Closed
    /// Workspace (⌘⇧T). Undoing that close returns the group shell to reopen
    /// them into.
    private func restoreRemovedGroup(_ group: SessionGroup, at index: Int) {
        // A group with this ID already back (redo of a redo, or a restore that
        // reused the ID) makes this inverse stale — refuse rather than
        // duplicate, and register nothing so no redo is offered for a no-op.
        guard !_groups.contains(where: { $0.id == group.id }) else { return }
        _groups.insert(group, at: min(index, _groups.count))
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        registerUndo(actionName: Self.closeGroupUndoActionName) { target in
            target.removeGroup(id: group.id)
        }
    }

    public func moveSession(
        id sessionID: TerminalSession.ID,
        toGroupID destinationGroupID: SessionGroup.ID,
        atIndex targetIndex: Int
    ) {
        guard let source = index.positionsBySessionID[sessionID] else { return }
        let sourceGroupID = _groups[source.groupIndex].id
        let sourceSessionIndex = source.sessionIndex
        guard
            WorkspaceTreeReducer.moveSession(
                in: &_groups,
                index: index,
                id: sessionID,
                toGroupID: destinationGroupID,
                atIndex: targetIndex
            )
        else {
            return
        }
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        registerUndo(
            actionName: String(
                localized: "Move Workspace",
                comment: "Undo action for moving a workspace within or between groups."
            )
        ) { target in
            // The captured source index is clamped by the reducer. A
            // non-undoable close can shift the restored workspace's old slot.
            target.moveSession(
                id: sessionID,
                toGroupID: sourceGroupID,
                atIndex: sourceSessionIndex
            )
        }
    }

    public func moveGroup(from sourceIndex: Int, to targetIndex: Int) {
        guard _groups.indices.contains(sourceIndex) else { return }
        let groupID = _groups[sourceIndex].id
        guard
            WorkspaceTreeReducer.moveGroup(
                in: &_groups,
                from: sourceIndex,
                to: targetIndex
            )
        else {
            return
        }
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        registerUndo(
            actionName: String(
                localized: "Move Group",
                comment: "Undo action for reordering a workspace group."
            )
        ) { target in
            // Resolve the moved group's index by ID at undo time: groups can be
            // added/removed between registration and undo, so a captured index
            // could reorder an unrelated group.
            guard let currentIndex = target._groups.firstIndex(where: { $0.id == groupID })
            else { return }
            // The original index is clamped by the reducer. Non-undoable
            // closes can shift the group away from its old slot.
            target.moveGroup(from: currentIndex, to: sourceIndex)
        }
    }

    public func isPinned(_ id: TerminalSession.ID) -> Bool {
        pinnedSessionIDs.contains(id)
    }

    public func togglePin(sessionID: TerminalSession.ID) {
        if let pinnedIndex = pinnedSessionIDs.firstIndex(of: sessionID) {
            pinnedSessionIDs.remove(at: pinnedIndex)
            return
        }
        guard session(id: sessionID) != nil else { return }
        pinnedSessionIDs.append(sessionID)
        // Pinned wins over lifted by construction, so a surviving sticky would
        // hijack the tile back into Needs Attention the moment it is unpinned.
        if attentionStickySessionID == sessionID {
            attentionStickySessionID = nil
        }
    }

    /// Uses `WorkspaceTreeReducer.moveGroup`'s index convention: `toIndex` is
    /// the desired FINAL index, not a pre-removal insertion point. It is clamped
    /// to the original array's bounds; the source's own position is a no-op.
    public func movePinnedSession(fromIndex: Int, toIndex: Int) {
        guard pinnedSessionIDs.indices.contains(fromIndex) else { return }
        let clampedTarget = max(0, min(toIndex, pinnedSessionIDs.count - 1))
        guard clampedTarget != fromIndex else { return }
        let id = pinnedSessionIDs.remove(at: fromIndex)
        pinnedSessionIDs.insert(id, at: min(clampedTarget, pinnedSessionIDs.count))
    }

    @discardableResult
    public func splitActivePane(
        orientation: TerminalSplitOrientation,
        in sessionID: TerminalSession.ID? = nil,
        workingDirectory: String? = nil
    ) -> TerminalPane.ID? {
        splitPane(on: orientation == .vertical ? .right : .down, in: sessionID, workingDirectory: workingDirectory)
    }

    @discardableResult
    public func splitPane(
        on edge: PaneMoveEdge,
        relativeTo anchor: TerminalPane.ID? = nil,
        in sessionID: TerminalSession.ID? = nil,
        workingDirectory: String? = nil,
        preserveFocus: Bool = false,
        browserTarget: String? = nil
    ) -> TerminalPane.ID? {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let result = PaneLayoutReducer.splitPane(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                anchor: anchor,
                on: edge,
                now: Date(),
                workingDirectory: workingDirectory,
                preserveFocus: preserveFocus,
                browserTarget: browserTarget
            )
        else {
            return nil
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = result.session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return result.newPaneID
    }

    @discardableResult
    public func openShellTab(in sessionID: TerminalSession.ID, local: Bool = false) -> TerminalPane.ID? {
        openTerminalTab(in: sessionID, local: local)
    }

    @discardableResult
    public func openTerminalTab(
        in sessionID: TerminalSession.ID, local: Bool = false, isBrowser: Bool = false, sourcePaneID: TerminalPane.ID? = nil
    ) -> TerminalPane.ID? {
        guard let position = position(for: sessionID),
            let result = PaneLayoutReducer.openTerminalTab(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                now: Date(), local: local, isBrowser: isBrowser, sourcePaneID: sourcePaneID
            )
        else { return nil }
        _groups[position.groupIndex].sessions[position.sessionIndex] = result.session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return result.newPaneID
    }

    @discardableResult
    public func openFileBrowser(in sessionID: TerminalSession.ID) -> Bool {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.openFileBrowser(
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    @discardableResult
    public func closeFileBrowser(in sessionID: TerminalSession.ID) -> Bool {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.closeFileBrowser(
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    /// Opens a document as a tab in the given session's (or the selected
    /// session's) document viewer, creating the viewer split when none exists.
    /// Focus stays on the existing terminal. Returns the new or existing tab ID
    /// on success, or `nil` if the session cannot be found.
    ///
    /// `associatedWith` records which terminal pane the document's send/stage
    /// actions target. Pass the initiating pane when the open context knows it
    /// (terminal link click, agent hook). By default, when `nil`, the session's
    /// `activePaneID` is captured HERE, at open time — the tab stores a concrete
    /// pane id, never a floating "whatever is active later" fallback.
    /// Document-to-document opens use `.preserveNil` so stale source tabs cannot
    /// silently retarget to whichever terminal happens to be active.
    @discardableResult
    public func openDocumentPane(
        fileURL: URL,
        in sessionID: TerminalSession.ID? = nil,
        associatedWith associatedTerminalPaneID: TerminalPane.ID? = nil,
        remoteResourceIdentity: ResourceIdentity? = nil,
        remoteReadPolicy: RemoteDocumentReadPolicy = .declaredIdentity,
        agentTranscriptIdentity: AgentTranscriptIdentity? = nil,
        branchChangesIdentity: BranchChangesIdentity? = nil,
        generatedDocumentKind: GeneratedDocumentKind? = nil,
        generatedDocumentTitle: String? = nil,
        associationPolicy: DocumentPaneAssociationPolicy = .captureActivePaneWhenNil,
        selectingNewTab: Bool? = nil
    ) -> DocumentPane.ID? {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID)
        else {
            return nil
        }
        let session = _groups[position.groupIndex].sessions[position.sessionIndex]
        let resolvedAssociation =
            associatedTerminalPaneID
            ?? (associationPolicy == .captureActivePaneWhenNil ? session.activePaneID : nil)
        // Default keeps the compose-guard behaviour: a selection swap remounts
        // the document view, so while a comment popover holds a typed draft,
        // append without selecting. Callers that refresh an already
        // open remote tab in the background (restore re-fetch) pass `false` so
        // a late SSH round-trip cannot steal the selected tab.
        let shouldSelectNewTab = selectingNewTab ?? !DocumentComposeGuard.isComposing()
        guard
            let result = PaneLayoutReducer.openDocumentTab(
                fileURL: fileURL,
                associatedTerminalPaneID: resolvedAssociation,
                remoteResourceIdentity: remoteResourceIdentity,
                remoteReadPolicy: remoteReadPolicy,
                agentTranscriptIdentity: agentTranscriptIdentity,
                branchChangesIdentity: branchChangesIdentity,
                generatedDocumentKind: generatedDocumentKind,
                generatedDocumentTitle: generatedDocumentTitle,
                in: session,
                now: Date(),
                selectingNewTab: shouldSelectNewTab
            )
        else {
            return nil
        }
        // Dedup of an already-selected tab returns the session untouched — skip
        // the write and the full derived-state rebuild, matching how
        // selectDocumentTab treats a no-op. Agent hooks can re-emit the same
        // open repeatedly; each must not re-index the whole store.
        if result.session != session {
            _groups[position.groupIndex].sessions[position.sessionIndex] = result.session
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }
        if shouldSelectNewTab {
            requestCompanionFocus(for: result.newTabID, in: result.session)
        }
        return result.newTabID
    }

    private func requestCompanionFocus(for tabID: DocumentPane.ID, in session: TerminalSession) {
        guard selectedSessionID == session.id,
            session.layout.firstDocumentGroup?.companion?.tabID == tabID
        else { return }
        companionFocusRequest = CompanionFocusRequest(sessionID: session.id, tabID: tabID)
    }

    /// Opens or selects an exact live review without changing the active terminal.
    @discardableResult
    public func openPullRequestPane(
        _ identity: PullRequestIdentity,
        in sessionID: TerminalSession.ID,
        associatedWith paneID: TerminalPane.ID
    ) -> DocumentPane.ID? {
        let shouldSelect = !DocumentComposeGuard.isComposing()
        guard let position = position(for: sessionID),
            let result = PaneLayoutReducer.openPullRequestTab(
                identity, associatedWith: paneID,
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                selectingNewTab: shouldSelect
            )
        else { return nil }
        _groups[position.groupIndex].sessions[position.sessionIndex] = result.session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        if shouldSelect { requestCompanionFocus(for: result.tabID, in: result.session) }
        return result.tabID
    }

    @discardableResult
    public func openIssuePane(
        _ identity: IssueIdentity, in sessionID: TerminalSession.ID, associatedWith paneID: TerminalPane.ID
    ) -> DocumentPane.ID? {
        let shouldSelect = !DocumentComposeGuard.isComposing()
        var tab = DocumentPane(identity: identity, associatedTerminalPaneID: paneID)
        tab.pullRequestOpenRequestID = UUID()
        guard let position = position(for: sessionID),
            let result = PaneLayoutReducer.openProviderTab(
                tab, in: _groups[position.groupIndex].sessions[position.sessionIndex], selectingNewTab: shouldSelect
            )
        else { return nil }
        _groups[position.groupIndex].sessions[position.sessionIndex] = result.session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        if shouldSelect { requestCompanionFocus(for: result.tabID, in: result.session) }
        return result.tabID
    }

    public func updateIssuePane(
        _ tab: DocumentPane, in sessionID: TerminalSession.ID,
        viewPosition: IssueViewPosition? = nil, pullRequest: PullRequestIdentity? = nil
    ) {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.updateIssueTab(
                tab, viewPosition: viewPosition, pullRequest: pullRequest,
                replacingMainSelection: !DocumentComposeGuard.isComposing(),
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else { return }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: pullRequest != nil))
    }

    public func updatePullRequestPane(
        _ tabID: DocumentPane.ID,
        in sessionID: TerminalSession.ID,
        viewState: PullRequestViewState? = nil,
        consumedOpenRequestID: UUID? = nil
    ) {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.updatePullRequestTab(
                tabID: tabID, viewState: viewState, consumedOpenRequestID: consumedOpenRequestID,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else { return }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
    }

    @discardableResult
    public func toggleCompanion(in sessionID: TerminalSession.ID, keepingFocus: Bool = false) -> PaneTab? {
        guard let position = position(for: sessionID),
            let (session, tab) = PaneLayoutReducer.toggleCompanion(
                in: _groups[position.groupIndex].sessions[position.sessionIndex], keepingFocus: keepingFocus
            )
        else { return nil }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return tab
    }

    public func resizeCompanion(firstFraction: Double, in sessionID: TerminalSession.ID) {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.resizeCompanion(
                firstFraction: firstFraction, in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else { return }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
    }

    /// Selects a tab in the given session's (or the selected session's) document
    /// viewer. Never changes `activePaneID` — switching documents must not move
    /// terminal focus.
    public func selectDocumentTab(
        tabID: DocumentPane.ID,
        in sessionID: TerminalSession.ID? = nil
    ) {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID)
        else { return }
        let session = _groups[position.groupIndex].sessions[position.sessionIndex]
        if session.layout.firstDocumentGroup?.companion?.tabID == tabID {
            if !DocumentComposeGuard.isComposing() { requestCompanionFocus(for: tabID, in: session) }
            return
        }
        guard let updated = PaneLayoutReducer.selectDocumentTab(tabID: tabID, in: session) else { return }
        _groups[position.groupIndex].sessions[position.sessionIndex] = updated
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
    }

    /// Closes the document tab identified by `documentID` in the given session
    /// (or the selected session). Closing the last tab collapses the viewer's
    /// split back to the terminal layout. When requested, focus follows the
    /// selected document to its successor if that successor is a shell.
    public func closeDocumentPane(
        documentID: DocumentPane.ID,
        in sessionID: TerminalSession.ID? = nil,
        focusSuccessor: Bool = false
    ) {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.closeDocumentTab(
                tabID: documentID,
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                focusSuccessor: focusSuccessor,
                now: Date()
            )
        else {
            return
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = prepareCompanionReturn(
            from: _groups[position.groupIndex].sessions[position.sessionIndex], to: session
        )
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
    }

    /// Replaces an existing document tab's file in-place (inline file-browser
    /// navigation), preserving the tab's terminal association; or, when the
    /// target file is already open in another tab, selects that tab and drops
    /// the navigating one. This is distinct from `openDocumentPane`, which adds
    /// a new tab for a different file.
    @discardableResult
    public func replaceDocumentPane(
        documentID: DocumentPane.ID,
        fileURL: URL,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.replaceDocumentTab(
                tabID: documentID,
                fileURL: fileURL,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    /// Replaces an awesoMux-rendered branch comparison in its originating tab.
    /// The tab stays in its current workspace and keeps its id and terminal
    /// association even if that terminal moved while the render was in flight.
    @discardableResult
    public func replaceBranchChangesDocumentPane(
        documentID: DocumentPane.ID,
        fileURL: URL,
        identity: BranchChangesIdentity
    ) -> BranchChangesTabReplacement? {
        guard let sessionID = sessionIDContainingDocumentTab(documentID),
            let position = position(for: sessionID)
        else {
            return nil
        }
        let previous = _groups[position.groupIndex].sessions[position.sessionIndex]
        guard
            let result = PaneLayoutReducer.replaceBranchChangesTab(
                tabID: documentID,
                fileURL: fileURL,
                identity: identity,
                in: previous
            )
        else {
            return nil
        }
        if result.session != previous {
            _groups[position.groupIndex].sessions[position.sessionIndex] = result.session
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }
        return BranchChangesTabReplacement(
            sessionID: sessionID,
            comparisonChanged: result.comparisonChanged
        )
    }

    public func setActivePane(id paneID: TerminalPane.ID, in sessionID: TerminalSession.ID) {
        if let position = position(for: sessionID),
            let session = PaneLayoutReducer.setActivePane(
                id: paneID,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        {
            let previousLayout = _groups[position.groupIndex].sessions[position.sessionIndex].layout
            _groups[position.groupIndex].sessions[position.sessionIndex] = session
            if previousLayout != session.layout {
                commit(WorkspaceMutationEffect(needsFullRebuild: true))
            }
        }
        // Re-arm the dwell on focus activation even when the pane was already
        // active (e.g. the window regains key on the active pane) so the active
        // pane's notification still gets the read-then-ack treatment.
        rescheduleAcknowledgementIfSelected(sessionID)
    }

    public func focusPane(
        _ direction: PaneFocusDirection,
        in sessionID: TerminalSession.ID? = nil
    ) {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.focusPane(
                direction,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        rescheduleAcknowledgementIfSelected(sessionID)
    }

    /// Returns `true` only when the active pane actually changed, so callers
    /// (e.g. the VoiceOver announcement) don't signal a move that didn't happen
    /// — the reducer returns nil for an already-active or out-of-range index.
    @discardableResult
    public func focusPane(
        at index: Int,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.focusPane(
                at: index,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        rescheduleAcknowledgementIfSelected(sessionID)
        return true
    }

    /// Re-arms the selection dwell after the active pane changes within the
    /// selected workspace. The dwell acks the ACTIVE pane only, so without
    /// re-baselining on the new active pane the pending dwell would bail and the
    /// new pane would stay loud — and focus/mouse activation that routes through
    /// here gets the same 500ms read guard as a workspace selection.
    private func rescheduleAcknowledgementIfSelected(_ sessionID: TerminalSession.ID) {
        guard sessionID == selectedSessionID else { return }
        scheduleAcknowledgementForSelectedSession()
    }

    public func resizeSplit(
        id splitID: TerminalSplit.ID,
        firstFraction: Double,
        in sessionID: TerminalSession.ID? = nil
    ) {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.resizeSplit(
                id: splitID,
                firstFraction: firstFraction,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
    }

    /// Returns true for a feasible layout, including a layout already balanced at this size.
    public func balanceSplits(in sessionID: TerminalSession.ID, size: CGSize) -> Bool {
        guard let position = position(for: sessionID) else { return false }
        var session = _groups[position.groupIndex].sessions[position.sessionIndex]
        guard let result = session.layout.balancingSplits(in: size) else { return false }
        if result.changed {
            session.layout = result.layout
            _groups[position.groupIndex].sessions[position.sessionIndex] = session
        }
        return true
    }

    public func resizeActiveSplit(by delta: Double, in sessionID: TerminalSession.ID? = nil) {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.resizeActiveSplit(
                by: delta,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
    }

    @discardableResult
    public func closeActivePane(in sessionID: TerminalSession.ID? = nil) -> TerminalPane.ID? {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            _groups[position.groupIndex].sessions[position.sessionIndex].layout.paneCount > 1,
            case let .pane(closedPaneID) = closePane(
                id: _groups[position.groupIndex].sessions[position.sessionIndex].activePaneID,
                in: sessionID
            )
        else {
            return nil
        }
        return closedPaneID
    }

    @discardableResult
    public func recycleActivePane(in sessionID: TerminalSession.ID? = nil) -> TerminalPane.ID? {
        recycleActivePane(in: sessionID, executionPlan: nil)
    }

    @discardableResult
    public func convertPaneToManagedSSH(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        target: RemoteTarget,
        sessionName: RemoteSessionName? = nil
    ) -> TerminalPane.ID? {
        guard let pane = session(id: sessionID)?.activePane,
            pane.id == paneID,
            pane.executionPlan == .local
        else {
            return nil
        }
        return recycleActivePane(
            in: sessionID,
            executionPlan: .ssh(Self.sshExecution(target: target, sessionName: sessionName))
        )
    }

    /// A named session is remote-owned; an unnamed one is the local-amx default.
    /// Non-optional deliberately: both arms satisfy `SSHExecution`'s invariant
    /// by construction, so an Optional here would be a nil case no caller could
    /// ever reach — the failable init still earns its `?` at the decode seam,
    /// where the input is untrusted JSON rather than these two branches.
    private static func sshExecution(
        target: RemoteTarget,
        sessionName: RemoteSessionName?
    ) -> SSHExecution {
        guard let sessionName else {
            return SSHExecution(target: target)
        }
        return SSHExecution(target: target, remoteSessionName: sessionName)
    }

    private func recycleActivePane(
        in sessionID: TerminalSession.ID?,
        executionPlan: PaneExecutionPlan?
    ) -> TerminalPane.ID? {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let result = PaneLayoutReducer.recycleActivePane(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                now: Date(),
                executionPlan: executionPlan
            )
        else {
            return nil
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = result.session
        shellActivityReducer.removeDebounce(paneID: result.discardedPaneID)
        shellActivityReducer.removePromptSeen(paneID: result.discardedPaneID)
        runtimeEventReducer.remove(paneID: result.discardedPaneID)
        // Recycle replaces a pane (a structural change), so full rebuild
        // recomputes unreadNotificationTotal from scratch — no separate unread
        // delta is needed here.
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return result.discardedPaneID
    }

    @discardableResult
    public func closePane(
        id paneID: TerminalPane.ID,
        in sessionID: TerminalSession.ID,
        origin: CloseOrigin = .user
    ) -> PaneCloseResult? {
        guard let position = position(for: sessionID),
            let close = PaneLayoutReducer.closePane(
                id: paneID,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return nil
        }

        switch close.result {
        case .session:
            closeSession(id: sessionID, origin: origin)
        case .pane:
            if let session = close.session {
                _groups[position.groupIndex].sessions[position.sessionIndex] = prepareCompanionReturn(
                    from: _groups[position.groupIndex].sessions[position.sessionIndex], to: session
                )
            }
            shellActivityReducer.removePromptSeen(paneID: paneID)
            shellActivityReducer.removeDebounce(paneID: paneID)
            runtimeEventReducer.remove(paneID: paneID)
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }

        return close.result
    }

    private func prepareCompanionReturn(from source: TerminalSession, to destination: TerminalSession) -> TerminalSession {
        guard let tabID = source.layout.firstDocumentGroup?.companionTab?.document?.id,
            let group = destination.layout.firstDocumentGroup, group.companion == nil, group.tab(id: tabID) != nil,
            beforeCompanionReturns?(source.id, tabID) == true
        else { return destination }
        return PaneLayoutReducer.selectDocumentTab(tabID: tabID, in: destination) ?? destination
    }

    public func canMovePaneToNewWorkspace(
        id paneID: TerminalPane.ID,
        in sessionID: TerminalSession.ID
    ) -> Bool {
        guard let position = position(for: sessionID) else { return false }
        return PaneLayoutReducer.movePaneToNewWorkspace(
            id: paneID,
            from: _groups[position.groupIndex].sessions[position.sessionIndex]
        ) != nil
    }

    @discardableResult
    public func movePaneToNewWorkspace(
        id paneID: TerminalPane.ID,
        in sessionID: TerminalSession.ID
    ) -> TerminalSession.ID? {
        guard let position = position(for: sessionID),
            let result = PaneLayoutReducer.movePaneToNewWorkspace(
                id: paneID,
                from: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return nil
        }

        // Insert before rewriting the source: the insert lands after the source
        // row, so the source index is unchanged, and a refused insert leaves
        // the pane where it was instead of removed from both workspaces.
        guard WorkspaceTreeReducer.insertSession(result.moved, after: sessionID, into: &_groups)
        else { return nil }
        _groups[position.groupIndex].sessions[position.sessionIndex] = prepareCompanionReturn(
            from: _groups[position.groupIndex].sessions[position.sessionIndex], to: result.source
        )
        // Document tabs associated with the moved pane deliberately stay in
        // the source with a stale association. `documentSendTarget` fails
        // closed, and `openDocumentPane` re-associates opportunistically when
        // the document is reopened; this move does not change that policy.
        // After the groups write: the rebuild prunes pins to live sessions.
        if pinnedSessionIDs.contains(sessionID) {
            let insertionIndex =
                pinnedSessionIDs.firstIndex(of: sessionID).map { $0 + 1 }
                ?? pinnedSessionIDs.endIndex
            // Pinned rows render in this array's order, so inherit directly
            // beneath the source instead of jumping to the section's end.
            pinnedSessionIDs.insert(result.moved.id, at: insertionIndex)
        }
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(result.moved.id)
            ))
        return result.moved.id
    }

    public func canReturnPaneToSourceWorkspace(sessionID: TerminalSession.ID) -> Bool {
        guard let movedPosition = position(for: sessionID),
            let origin = _groups[movedPosition.groupIndex].sessions[movedPosition.sessionIndex].moveOrigin,
            origin.sourceSessionID != sessionID,
            let sourcePosition = position(for: origin.sourceSessionID),
            sourcePosition != movedPosition
        else {
            return false
        }
        return PaneLayoutReducer.returnPane(
            from: _groups[movedPosition.groupIndex].sessions[movedPosition.sessionIndex],
            to: _groups[sourcePosition.groupIndex].sessions[sourcePosition.sessionIndex]
        ) != nil
    }

    public func returnPaneToSourceWorkspace(sessionID: TerminalSession.ID) -> Bool {
        guard let movedPosition = position(for: sessionID) else { return false }
        let moved = _groups[movedPosition.groupIndex].sessions[movedPosition.sessionIndex]
        guard let origin = moved.moveOrigin,
            origin.sourceSessionID != sessionID,
            let sourcePosition = position(for: origin.sourceSessionID),
            sourcePosition != movedPosition,
            var source = PaneLayoutReducer.returnPane(
                from: moved,
                to: _groups[sourcePosition.groupIndex].sessions[sourcePosition.sessionIndex],
                parentSplitIDIsLive: _groups.contains { group in
                    group.sessions.contains { $0.id != sessionID && $0.layout.split(id: origin.parentSplitID) != nil }
                }
            )
        else {
            return false
        }

        let originalLayout = _groups[sourcePosition.groupIndex].sessions[sourcePosition.sessionIndex].layout
        // Returning a pane is also an undo of its move. Keep the recorded
        // geometry when the source still has the same panes in the same order.
        if let originalPaneIDs = origin.sourcePaneIDsAfterMove, originalLayout.paneIDs != originalPaneIDs {
            source.layout = source.layout.resizingAfterPaneCountChange(from: originalLayout)
        }
        _groups[sourcePosition.groupIndex].sessions[sourcePosition.sessionIndex] = source
        // Not `closeSession`: that records a recently-closed entry and wipes
        // pane-keyed runtime state for a pane that is still alive in the source.
        _groups[movedPosition.groupIndex].sessions.remove(at: movedPosition.sessionIndex)
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(origin.sourceSessionID)
            ))
        return true
    }

    /// Moves a pane against a workspace edge, reparenting the remaining tree
    /// under a new root split. Returns `true` only when the move actually
    /// happened, so callers can disable a command that would be a no-op.
    @discardableResult
    public func movePane(
        id paneID: TerminalPane.ID,
        toWorkspaceEdge edge: PaneMoveEdge,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.movePane(
                id: paneID,
                toWorkspaceEdge: edge,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    /// Moves a pane onto an edge of another pane, splitting the target in place.
    /// Returns `true` only when the move actually happened.
    @discardableResult
    public func movePane(
        id paneID: TerminalPane.ID,
        adjacentToPane targetID: TerminalPane.ID,
        onEdge edge: PaneMoveEdge,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.movePane(
                id: paneID,
                adjacentToPane: targetID,
                onEdge: edge,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    /// Exchanges two panes' positions, leaving tree shape and fractions intact.
    /// Returns `true` only when the swap actually happened.
    @discardableResult
    public func swapPanes(
        firstID: TerminalPane.ID,
        secondID: TerminalPane.ID,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.swapPanes(
                firstID: firstID,
                secondID: secondID,
                in: _groups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    public func canMovePane(
        id paneID: TerminalPane.ID,
        toWorkspaceEdge edge: PaneMoveEdge,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID)
        else {
            return false
        }
        return PaneLayoutReducer.canMovePane(
            id: paneID,
            toWorkspaceEdge: edge,
            in: _groups[position.groupIndex].sessions[position.sessionIndex]
        )
    }

    public func canMovePane(
        id paneID: TerminalPane.ID,
        adjacentToPane targetID: TerminalPane.ID,
        onEdge edge: PaneMoveEdge,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID)
        else {
            return false
        }
        return PaneLayoutReducer.canMovePane(
            id: paneID,
            adjacentToPane: targetID,
            onEdge: edge,
            in: _groups[position.groupIndex].sessions[position.sessionIndex]
        )
    }

    public func canSwapPanes(
        firstID: TerminalPane.ID,
        secondID: TerminalPane.ID,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID)
        else {
            return false
        }
        return PaneLayoutReducer.canSwapPanes(
            firstID: firstID,
            secondID: secondID,
            in: _groups[position.groupIndex].sessions[position.sessionIndex]
        )
    }

    @discardableResult
    public func clearStaleErrorIfPresent(
        id: TerminalSession.ID,
        paneID: TerminalPane.ID? = nil
    ) -> Bool {
        guard let position = position(for: id) else { return false }
        let now = Date()
        let didChange = WorkspaceAttentionReducer.clearStaleErrorIfPresent(
            &_groups[position.groupIndex].sessions[position.sessionIndex],
            paneID: paneID,
            now: now
        )
        if didChange {
            commit(
                WorkspaceMutationEffect(riskSessionIDs: [id]),
                now: now
            )
        }
        return didChange
    }

}
