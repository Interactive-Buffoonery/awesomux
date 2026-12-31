import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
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

        let session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        let group = mutableGroups[position.groupIndex]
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
                in: mutableGroups,
                at: position
            )
            : selectedSessionID

        for paneID in session.layout.paneIDs {
            runtimeEventReducer.remove(paneID: paneID)
            shellActivityReducer.removePromptSeen(paneID: paneID)
            shellActivityReducer.removeDebounce(paneID: paneID)
        }
        mutableGroups[position.groupIndex].sessions.remove(at: position.sessionIndex)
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
            in: &mutableGroups,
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
            in: &mutableGroups,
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
        guard let group = mutableGroups.first(where: { $0.id == id }) else { return false }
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
        guard let removedIndex = mutableGroups.firstIndex(where: { $0.id == id }) else { return false }
        let removed = mutableGroups[removedIndex]
        guard WorkspaceTreeReducer.removeGroup(in: &mutableGroups, id: id) else { return false }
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
        guard !mutableGroups.contains(where: { $0.id == group.id }) else { return }
        mutableGroups.insert(group, at: min(index, mutableGroups.count))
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
        let sourceGroupID = mutableGroups[source.groupIndex].id
        let sourceSessionIndex = source.sessionIndex
        guard
            WorkspaceTreeReducer.moveSession(
                in: &mutableGroups,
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
        guard mutableGroups.indices.contains(sourceIndex) else { return }
        let groupID = mutableGroups[sourceIndex].id
        guard
            WorkspaceTreeReducer.moveGroup(
                in: &mutableGroups,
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
            guard let currentIndex = target.mutableGroups.firstIndex(where: { $0.id == groupID })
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
}
