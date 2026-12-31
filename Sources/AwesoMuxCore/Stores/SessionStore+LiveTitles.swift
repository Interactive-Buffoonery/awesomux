import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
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

    /// Re-seeds live boxes on the publishing path, from `mutableGroups`' `set` and
    /// `_modify`, so every writer refreshes the mirrors that shadow storage.
    /// The silent OSC path bypasses those accessors and uses `tickLiveTitle`.
    /// `adopt` is value-guarded, so unrelated mutations publish nothing.
    ///
    /// `storedSessionForLiveTitleBox` checks bounds and identity while the index
    /// awaits repair by `commit`; `reconcileLiveTitleBoxes` refreshes boxes
    /// afterward.
    ///
    /// Precondition: no `LiveTitleBox` observer mutates `mutableGroups` synchronously
    /// inside `onChange`. `adopt` publishes while the enclosing write is on the
    /// stack: a re-entrant write could refresh a newer value, then be overwritten
    /// when the outer write resumes with its captured session. Production
    /// consumers are SwiftUI bodies that schedule a render. Deferring this
    /// refresh would let storage and its preferred mirror diverge.
    func refreshLiveTitleBoxes() {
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
}
