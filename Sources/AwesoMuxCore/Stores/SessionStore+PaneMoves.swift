import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
    public func canMovePaneToNewWorkspace(
        id paneID: TerminalPane.ID,
        in sessionID: TerminalSession.ID
    ) -> Bool {
        guard let position = position(for: sessionID) else { return false }
        return PaneLayoutReducer.movePaneToNewWorkspace(
            id: paneID,
            from: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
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
                from: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return nil
        }

        // Insert before rewriting the source: the insert lands after the source
        // row, so the source index is unchanged, and a refused insert leaves
        // the pane where it was instead of removed from both workspaces.
        guard WorkspaceTreeReducer.insertSession(result.moved, after: sessionID, into: &mutableGroups)
        else { return nil }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = prepareCompanionReturn(
            from: mutableGroups[position.groupIndex].sessions[position.sessionIndex], to: result.source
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
            let origin = mutableGroups[movedPosition.groupIndex].sessions[movedPosition.sessionIndex].moveOrigin,
            origin.sourceSessionID != sessionID,
            let sourcePosition = position(for: origin.sourceSessionID),
            sourcePosition != movedPosition
        else {
            return false
        }
        return PaneLayoutReducer.returnPane(
            from: mutableGroups[movedPosition.groupIndex].sessions[movedPosition.sessionIndex],
            to: mutableGroups[sourcePosition.groupIndex].sessions[sourcePosition.sessionIndex]
        ) != nil
    }

    public func returnPaneToSourceWorkspace(sessionID: TerminalSession.ID) -> Bool {
        guard let movedPosition = position(for: sessionID) else { return false }
        let moved = mutableGroups[movedPosition.groupIndex].sessions[movedPosition.sessionIndex]
        guard let origin = moved.moveOrigin,
            origin.sourceSessionID != sessionID,
            let sourcePosition = position(for: origin.sourceSessionID),
            sourcePosition != movedPosition,
            var source = PaneLayoutReducer.returnPane(
                from: moved,
                to: mutableGroups[sourcePosition.groupIndex].sessions[sourcePosition.sessionIndex],
                parentSplitIDIsLive: mutableGroups.contains { group in
                    group.sessions.contains { $0.id != sessionID && $0.layout.split(id: origin.parentSplitID) != nil }
                }
            )
        else {
            return false
        }

        let originalLayout = mutableGroups[sourcePosition.groupIndex].sessions[sourcePosition.sessionIndex].layout
        // Returning a pane is also an undo of its move. Keep the recorded
        // geometry when the source still has the same panes in the same order.
        if let originalPaneIDs = origin.sourcePaneIDsAfterMove, originalLayout.paneIDs != originalPaneIDs {
            source.layout = source.layout.resizingAfterPaneCountChange(from: originalLayout)
        }
        mutableGroups[sourcePosition.groupIndex].sessions[sourcePosition.sessionIndex] = source
        // Not `closeSession`: that records a recently-closed entry and wipes
        // pane-keyed runtime state for a pane that is still alive in the source.
        mutableGroups[movedPosition.groupIndex].sessions.remove(at: movedPosition.sessionIndex)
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
            in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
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
            in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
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
            in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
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
            &mutableGroups[position.groupIndex].sessions[position.sessionIndex],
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
