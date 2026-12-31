import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
    public var selectedSession: TerminalSession? {
        guard let selectedSessionID else { return nil }
        return session(id: selectedSessionID)
    }

    public func session(id: TerminalSession.ID) -> TerminalSession? {
        guard let position = index.positionsBySessionID[id] else {
            return nil
        }
        return mutableGroups[position.groupIndex].sessions[position.sessionIndex]
    }

    /// The workspace that owns `paneID` right now, wherever it has been moved to.
    ///
    /// A pane keeps its id when "Move Pane to New Workspace" rehomes it, so any
    /// deferred work holding a pane id from earlier has to re-resolve the owner
    /// rather than trust the workspace it started in — otherwise a live moved
    /// pane reads as a closed one.
    public func sessionIDContainingPane(_ paneID: TerminalPane.ID) -> TerminalSession.ID? {
        mutableGroups.lazy.flatMap(\.sessions).first { $0.layout.pane(id: paneID) != nil }?.id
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
        mutableGroups.lazy.flatMap(\.sessions).first {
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
        mutableGroups.lazy.flatMap(\.sessions).filter { $0.isCloseRisk(at: now) }
    }

    func sessionsAtRiskOnQuit(at now: Date) -> [TerminalSession] {
        guard hasUniqueSessionIDs else {
            // The ID-keyed cache can't distinguish WHICH duplicate-ID occurrence
            // is actually at risk (`position(for:)` always resolves to the first
            // one) — fall back to evaluating every session value directly, same
            // as before this cache existed, rather than risk under-reporting
            // quit risk for a session that's merely a duplicate.
            return mutableGroups.lazy.flatMap(\.sessions).filter { $0.isQuitRisk(at: now) }
        }
        let freshRiskIDs = freshnessCandidateSessionIDsCurrentlyAtRisk(at: now)
        // Walk `mutableGroups` in order (not the sets) to preserve existing workspace-order determinism.
        return mutableGroups.lazy.flatMap(\.sessions).filter {
            index.durableAtRiskSessionIDs.contains($0.id) || freshRiskIDs.contains($0.id)
        }
    }

    public var sessionsAtRiskOnQuitCount: Int {
        sessionsAtRiskOnQuitCount(at: Date())
    }

    func sessionsAtRiskOnQuitCount(at now: Date) -> Int {
        guard hasUniqueSessionIDs else {
            return mutableGroups.lazy.flatMap(\.sessions).reduce(0) { $0 + ($1.isQuitRisk(at: now) ? 1 : 0) }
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
        let allIDs = mutableGroups.flatMap { $0.sessions.map(\.id) }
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
            return mutableGroups[position.groupIndex].sessions[position.sessionIndex]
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
                mutableGroups.lazy.flatMap(\.sessions).filter { $0.isQuitRisk(at: now) }.map(\.id)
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
            let currentPane = mutableGroups[position.groupIndex]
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
        mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout =
            mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout.mappingPanes { pane in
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
            to: &mutableGroups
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
        // passing `&mutableGroups` directly copies back on return every call (even with
        // no change), re-rendering the whole sidebar on every idle shell sample.
        // Publish only when a pane's activity changed.
        var copy = mutableGroups
        let result = shellActivityReducer.update(snapshots: snapshots, groups: &copy, now: now)
        if result.didChange {
            mutableGroups = copy
        }
        return result.hasPendingDebounce
    }

    public func selectFirstSessionIfNeeded() {
        guard selectedSessionID == nil else { return }
        selectedSessionID = WorkspaceTreeReducer.firstSessionID(in: mutableGroups)
    }

    public func snapshot() -> SessionSnapshot {
        // Filter at serialization time, not just at close/reopen/launch:
        // prune is otherwise lazy, and every debounced save would re-stamp
        // expired paths into backup history (ADR 0015).
        let cutoff = Date().addingTimeInterval(-Self.recentlyClosedTTL)
        return SessionSnapshot(
            groups: mutableGroups,
            selectedSessionID: selectedSessionID,
            recentlyClosed: recentlyClosed.filter { $0.closedAt >= cutoff },
            pinnedSessionIDs: pinnedSessionIDs
        )
    }
}
