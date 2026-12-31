import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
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
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = result.session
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                now: Date(), local: local, isBrowser: isBrowser, sourcePaneID: sourcePaneID
            )
        else { return nil }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = result.session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return result.newPaneID
    }

    @discardableResult
    public func openFileBrowser(in sessionID: TerminalSession.ID) -> Bool {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.openFileBrowser(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    @discardableResult
    public func closeFileBrowser(in sessionID: TerminalSession.ID) -> Bool {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.closeFileBrowser(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
        let session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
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
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = result.session
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }
        if shouldSelectNewTab {
            requestCompanionFocus(for: result.newTabID, in: result.session)
        }
        return result.newTabID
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                selectingNewTab: shouldSelect
            )
        else { return nil }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = result.session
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
                tab, in: mutableGroups[position.groupIndex].sessions[position.sessionIndex], selectingNewTab: shouldSelect
            )
        else { return nil }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = result.session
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else { return }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else { return }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
    }

    @discardableResult
    public func toggleCompanion(in sessionID: TerminalSession.ID, keepingFocus: Bool = false) -> PaneTab? {
        guard let position = position(for: sessionID),
            let (session, tab) = PaneLayoutReducer.toggleCompanion(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex], keepingFocus: keepingFocus
            )
        else { return nil }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return tab
    }

    public func resizeCompanion(firstFraction: Double, in sessionID: TerminalSession.ID) {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.resizeCompanion(
                firstFraction: firstFraction, in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else { return }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
        let session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        if session.layout.firstDocumentGroup?.companion?.tabID == tabID {
            if !DocumentComposeGuard.isComposing() { requestCompanionFocus(for: tabID, in: session) }
            return
        }
        guard let updated = PaneLayoutReducer.selectDocumentTab(tabID: tabID, in: session) else { return }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = updated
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                focusSuccessor: focusSuccessor,
                now: Date()
            )
        else {
            return
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = prepareCompanionReturn(
            from: mutableGroups[position.groupIndex].sessions[position.sessionIndex], to: session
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
        let previous = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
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
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = result.session
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }
        return BranchChangesTabReplacement(
            sessionID: sessionID,
            comparisonChanged: result.comparisonChanged
        )
    }
}
