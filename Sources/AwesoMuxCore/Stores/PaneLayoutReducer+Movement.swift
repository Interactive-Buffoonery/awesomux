import AwesoMuxBridgeProtocol
import Foundation

extension PaneLayoutReducer {
    static func movePaneToNewWorkspace(
        id paneID: TerminalPane.ID,
        from session: TerminalSession
    ) -> (source: TerminalSession, moved: TerminalSession)? {
        guard let pane = session.layout.splitTreePane(id: paneID),
            pane.executionPlan == .local,
            session.layout.splitTreePaneIDs.count > 1,
            let origin = session.layout.moveOrigin(of: paneID),
            let close = closePane(id: paneID, in: session, automaticallySize: false),
            case .pane = close.result,
            let source = close.session
        else {
            return nil
        }

        var moved = TerminalSession(
            title: pane.title,
            workingDirectory: pane.workingDirectory,
            isTitleUserEdited: false,
            notificationsMuted: session.notificationsMuted,
            moveOrigin: PaneMoveOrigin(
                sourceSessionID: session.id,
                paneID: pane.id,
                parentSplitID: origin.parentSplitID,
                sibling: origin.sibling,
                edge: origin.edge,
                fraction: origin.fraction,
                preservesFraction: session.layout.split(id: origin.parentSplitID)?.preservesFraction,
                sourcePaneIDsAfterMove: source.layout.paneIDs
            ),
            layout: .pane(pane)
        )
        syncSessionChromeToActivePane(&moved)
        return (source, moved)
    }

    /// `parentSplitIDIsLive` lets the store report whether the recorded
    /// parent id already exists in ANY surviving workspace, since a reducer
    /// over two sessions cannot see the others.
    static func returnPane(
        from moved: TerminalSession,
        to source: TerminalSession,
        parentSplitIDIsLive: Bool = false
    ) -> TerminalSession? {
        guard let origin = moved.moveOrigin,
            moved.id != source.id,
            origin.sourceSessionID == source.id,
            case let .pane(pane) = moved.layout,
            // The moved row may have been split and its original pane closed.
            // Return must never graft a pane that was never in the source.
            pane.id == origin.paneID,
            let layout = source.layout.restoringPane(
                pane,
                beside: origin.sibling,
                // A restore that re-minted ids, or a reopened source, can
                // already hold this id; never introduce a duplicate split.
                parentSplitID: parentSplitIDIsLive || source.layout.split(id: origin.parentSplitID) != nil
                    ? UUID() : origin.parentSplitID,
                on: origin.edge,
                fraction: origin.fraction,
                preservesFraction: origin.preservesFraction
            )
                ?? source.layout.splittingPane(
                    id: source.activePaneID,
                    adding: pane,
                    on: origin.edge
                )
        else {
            return nil
        }

        var source = source
        source.layout = layout
        source.activePaneID = pane.id
        syncSessionChromeToActivePane(&source)
        return source
    }

    /// Moves a pane to a workspace edge and focuses it.
    static func movePane(
        id paneID: TerminalPane.ID,
        toWorkspaceEdge edge: PaneMoveEdge,
        in session: TerminalSession
    ) -> TerminalSession? {
        guard let pane = session.layout.splitTreePane(id: paneID),
            session.layout.splitTreePaneIDs.count > 1,
            let remainder = session.layout.removingPane(id: paneID)
        else {
            return nil
        }

        let nextLayout = remainder.wrappedInRootSplit(adding: pane, on: edge)
        guard !nextLayout.isStructurallyEquivalent(to: session.layout) else {
            return nil
        }

        return applyingMovedLayout(nextLayout, focusing: paneID, in: session)
    }

    /// Moves a pane next to another pane and focuses it.
    static func movePane(
        id paneID: TerminalPane.ID,
        adjacentToPane targetID: TerminalPane.ID,
        onEdge edge: PaneMoveEdge,
        in session: TerminalSession
    ) -> TerminalSession? {
        guard paneID != targetID,
            let pane = session.layout.splitTreePane(id: paneID),
            session.layout.splitTreePane(id: targetID) != nil,
            session.layout.splitTreePaneIDs.count > 1,
            let remainder = session.layout.removingPane(id: paneID),
            let nextLayout = remainder.splittingPane(id: targetID, adding: pane, on: edge),
            !nextLayout.isStructurallyEquivalent(to: session.layout)
        else {
            return nil
        }

        return applyingMovedLayout(nextLayout, focusing: paneID, in: session)
    }

    /// Swaps two panes without changing split shape.
    static func swapPanes(
        firstID: TerminalPane.ID,
        secondID: TerminalPane.ID,
        in session: TerminalSession
    ) -> TerminalSession? {
        guard let nextLayout = session.layout.swappingPanes(firstID, secondID) else {
            return nil
        }

        return applyingMovedLayout(nextLayout, focusing: firstID, in: session)
    }

    static func canMovePane(
        id paneID: TerminalPane.ID,
        toWorkspaceEdge edge: PaneMoveEdge,
        in session: TerminalSession
    ) -> Bool {
        movePane(id: paneID, toWorkspaceEdge: edge, in: session) != nil
    }

    static func canMovePane(
        id paneID: TerminalPane.ID,
        adjacentToPane targetID: TerminalPane.ID,
        onEdge edge: PaneMoveEdge,
        in session: TerminalSession
    ) -> Bool {
        movePane(id: paneID, adjacentToPane: targetID, onEdge: edge, in: session) != nil
    }

    static func canSwapPanes(
        firstID: TerminalPane.ID,
        secondID: TerminalPane.ID,
        in session: TerminalSession
    ) -> Bool {
        swapPanes(firstID: firstID, secondID: secondID, in: session) != nil
    }

    private static func applyingMovedLayout(
        _ layout: TerminalPaneLayout,
        focusing paneID: TerminalPane.ID,
        in session: TerminalSession
    ) -> TerminalSession {
        var session = session
        session.layout = layout
        session.activePaneID = paneID
        syncSessionChromeToActivePane(&session)
        return session
    }

    static func recycleActivePane(
        in session: TerminalSession,
        now: Date,
        executionPlan: PaneExecutionPlan? = nil
    ) -> RecycleResult? {
        var session = session
        guard let activePane = session.activePane, !activePane.isBrowser else {
            return nil
        }

        let recycledPane = TerminalPane(
            title: Self.freshPaneSeedTitle(from: activePane),
            workingDirectory: activePane.workingDirectory,
            color: activePane.color,
            lastAgentStateChangeAt: now,
            executionPlan: executionPlan ?? activePane.executionPlan
        )
        guard
            var layout = session.layout.replacingPane(
                id: activePane.id,
                with: .pane(recycledPane)
            )
        else {
            return nil
        }

        // Recycle mints a new pane ID; document tabs and an empty Files browser
        // should follow it.
        if var group = layout.firstDocumentGroup {
            let needsRewrite =
                group.tabs.contains { $0.associatedTerminalPaneID == activePane.id }
                || group.browserSourcePaneID == activePane.id
                || group.companion?.anchorPaneID == activePane.id
            if needsRewrite {
                group.mapDocuments { tab in
                    var tab = tab
                    if tab.associatedTerminalPaneID == activePane.id {
                        tab.associatedTerminalPaneID = recycledPane.id
                    }
                    return tab
                }
                if group.browserSourcePaneID == activePane.id {
                    group.browserSourcePaneID = recycledPane.id
                }
                if group.companion?.anchorPaneID == activePane.id {
                    group.companion?.anchorPaneID = recycledPane.id
                }
                layout = layout.replacingDocumentGroup(id: group.id, with: group) ?? layout
            }
        }

        session.layout = layout
        session.activePaneID = recycledPane.id
        syncSessionChromeToActivePane(&session)

        return RecycleResult(
            session: session,
            discardedPaneID: activePane.id
        )
    }
}
