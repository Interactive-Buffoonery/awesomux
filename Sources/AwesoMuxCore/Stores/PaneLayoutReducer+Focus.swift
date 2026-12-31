import AwesoMuxBridgeProtocol
import Foundation

extension PaneLayoutReducer {
    static func setActivePane(
        id paneID: TerminalPane.ID,
        in session: TerminalSession
    ) -> TerminalSession? {
        guard let pane = session.layout.pane(id: paneID),
            session.activePaneID != paneID || (pane.isBrowser && !session.layout.visiblePaneIDs.contains(paneID))
        else {
            return nil
        }

        var session = session
        session.layout = session.layout.selectingTerminalTab(id: paneID)
        session.activePaneID = paneID
        syncSessionChromeToActivePane(&session)
        return session
    }

    static func focusPane(
        _ direction: PaneFocusDirection,
        in session: TerminalSession
    ) -> TerminalSession? {
        var session = session
        let paneIDs = session.layout.visiblePaneIDs
        guard !paneIDs.isEmpty else {
            return nil
        }

        guard let activeIndex = paneIDs.firstIndex(of: session.activePaneID) else {
            session.activePaneID = paneIDs[0]
            return session
        }

        let nextIndex: Int
        switch direction {
        case .next:
            nextIndex = (activeIndex + 1) % paneIDs.count
        case .previous:
            nextIndex = (activeIndex - 1 + paneIDs.count) % paneIDs.count
        }

        session.activePaneID = paneIDs[nextIndex]
        syncSessionChromeToActivePane(&session)
        return session
    }

    static func focusPane(
        at index: Int,
        in session: TerminalSession
    ) -> TerminalSession? {
        let paneIDs = session.layout.visiblePaneIDs
        guard index >= 1, index <= paneIDs.count else {
            return nil
        }

        let targetID = paneIDs[index - 1]
        guard targetID != session.activePaneID else {
            return nil
        }

        var session = session
        session.activePaneID = targetID
        syncSessionChromeToActivePane(&session)
        return session
    }

    static func resizeSplit(
        id splitID: TerminalSplit.ID,
        firstFraction: Double,
        in session: TerminalSession
    ) -> TerminalSession? {
        guard session.layout.split(id: splitID) != nil else {
            return nil
        }

        let nextLayout = session.layout.resizingSplit(
            id: splitID,
            firstFraction: firstFraction,
            manually: true
        )
        guard nextLayout != session.layout else {
            return nil
        }

        var session = session
        session.layout = nextLayout
        return session
    }

    static func resizeActiveSplit(
        by delta: Double,
        in session: TerminalSession
    ) -> TerminalSession? {
        if let companion = session.layout.firstDocumentGroup?.companion, companion.tabID == session.activePaneID {
            return resizeCompanion(firstFraction: companion.firstFraction - delta, in: session)
        }
        guard
            let nextLayout = session.layout.resizingSplit(
                containing: session.activePaneID,
                by: delta
            ), nextLayout != session.layout
        else {
            return nil
        }

        var session = session
        session.layout = nextLayout
        return session
    }

    static func closePane(
        id paneID: TerminalPane.ID,
        in session: TerminalSession,
        automaticallySize: Bool = true
    ) -> (result: PaneCloseResult, session: TerminalSession?)? {
        var session = session
        guard session.layout.contains(paneID: paneID) else { return nil }
        guard var layout = session.layout.removingPane(id: paneID) else {
            return (.session(session.id, paneIDs: session.layout.paneIDs), nil)
        }
        if let companion = session.layout.firstDocumentGroup?.companion,
            companion.anchorPaneID == paneID, companion.tabID == session.activePaneID
        {
            layout = layout.selectingTerminalTab(id: companion.tabID)
        }

        let activeReplacementID: TerminalPane.ID
        if session.activePaneID != paneID, layout.visiblePaneIDs.contains(session.activePaneID) {
            activeReplacementID = session.activePaneID
        } else if let companion = session.layout.firstDocumentGroup?.companion, companion.tabID == paneID {
            activeReplacementID = companion.anchorPaneID
        } else if session.layout.firstDocumentGroup?.selectedTerminal?.id == paneID {
            activeReplacementID = layout.firstDocumentGroup?.selectedTerminal?.id ?? layout.firstPaneID
        } else if session.layout.splitTreePaneIDs == [paneID] {
            activeReplacementID = layout.firstPaneID
        } else {
            let previousIndex = session.layout.visiblePaneIDs.firstIndex(of: paneID) ?? 0
            let visibleIDs = layout.visiblePaneIDs
            activeReplacementID = visibleIDs.isEmpty ? layout.firstPaneID : visibleIDs[min(previousIndex, visibleIDs.count - 1)]
        }

        session.layout = automaticallySize ? layout.resizingAfterPaneCountChange(from: session.layout) : layout
        session.activePaneID = activeReplacementID
        syncSessionChromeToActivePane(&session)
        return (.pane(paneID), session)
    }
}
