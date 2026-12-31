import AwesoMuxBridgeProtocol
import Foundation

extension PaneLayoutReducer {
    static func openPullRequestTab(
        _ identity: PullRequestIdentity,
        associatedWith paneID: TerminalPane.ID,
        in session: TerminalSession,
        selectingNewTab: Bool
    ) -> (session: TerminalSession, tabID: DocumentPane.ID)? {
        var tab = DocumentPane(identity: identity, associatedTerminalPaneID: paneID)
        tab.pullRequestOpenRequestID = UUID()
        return openProviderTab(tab, in: session, selectingNewTab: selectingNewTab)
    }

    static func openProviderTab(
        _ incoming: DocumentPane, in session: TerminalSession, selectingNewTab: Bool
    ) -> (session: TerminalSession, tabID: DocumentPane.ID)? {
        guard let paneID = incoming.associatedTerminalPaneID, session.layout.pane(id: paneID) != nil else { return nil }
        var session = session
        var tab = incoming
        if var group = session.layout.firstDocumentGroup {
            if let existing = group.tabs.first(where: {
                if let issue = incoming.issueIdentity { return $0.issueIdentity?.webURL == issue.webURL }
                return $0.pullRequestIdentity == incoming.pullRequestIdentity
            }),
                let index = group.entries.firstIndex(where: { $0.id == existing.id })
            {
                if let issue = incoming.issueIdentity, existing.issueIdentity != issue {
                    tab = DocumentPane(id: existing.id, identity: issue, associatedTerminalPaneID: paneID)
                } else {
                    tab = existing
                    tab.associatedTerminalPaneID = paneID
                }
                tab.pullRequestOpenRequestID = incoming.pullRequestOpenRequestID
                group.replaceEntry(at: index, with: .document(tab))
            } else {
                group.entries.append(.document(tab))
            }
            group.browserSourcePaneID = nil
            if selectingNewTab || group.selectedTabID == nil, group.companion?.tabID != tab.id {
                group.selectedTabID = tab.id
            }
            guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else { return nil }
            applyDocumentLayout(layout, in: &session)
        } else {
            session.layout = .split(
                TerminalSplit(
                    orientation: .vertical, first: session.layout,
                    second: .documentGroup(DocumentGroup(tabs: [tab], selectedTabID: tab.id)),
                    firstFraction: 0.6
                ))
        }
        return (session, tab.id)
    }

    static func updateIssueTab(
        _ previous: DocumentPane, viewPosition: IssueViewPosition?, pullRequest: PullRequestIdentity?,
        replacingMainSelection: Bool = true, in session: TerminalSession
    ) -> TerminalSession? {
        guard var group = session.layout.firstDocumentGroup,
            let index = group.entries.firstIndex(where: { $0.id == previous.id }),
            var tab = group.entries[index].document, let identity = previous.issueIdentity, tab.issueIdentity == identity
        else { return nil }
        if let pullRequest {
            if var existing = group.tabs.first(where: { $0.pullRequestIdentity == pullRequest }),
                let existingIndex = group.entries.firstIndex(where: { $0.id == existing.id })
            {
                let shouldSelect =
                    group.selectedTabID == tab.id || (group.companion?.tabID == tab.id && replacingMainSelection)
                // Opening the issue asked for this content, so an unloaded restored review must load too.
                existing.pullRequestOpenRequestID = UUID()
                group.replaceEntry(at: existingIndex, with: .document(existing))
                group.removeEntry(at: index)
                if shouldSelect, group.companion?.tabID != existing.id { group.selectedTabID = existing.id }
            } else {
                tab = DocumentPane(id: tab.id, identity: pullRequest, associatedTerminalPaneID: tab.associatedTerminalPaneID)
                tab.pullRequestOpenRequestID = UUID()
                group.replaceEntry(at: index, with: .document(tab))
            }
        } else if let viewPosition, tab.issueViewPosition != viewPosition {
            tab.issueViewPosition = viewPosition
            group.replaceEntry(at: index, with: .document(tab))
        } else {
            return nil
        }
        guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else { return nil }
        var session = session
        applyDocumentLayout(layout, in: &session)
        return session
    }

    static func updatePullRequestTab(
        tabID: DocumentPane.ID,
        viewState: PullRequestViewState? = nil,
        consumedOpenRequestID: UUID? = nil,
        in session: TerminalSession
    ) -> TerminalSession? {
        guard var group = session.layout.firstDocumentGroup,
            let index = group.entries.firstIndex(where: { $0.id == tabID }),
            let previous = group.entries[index].document, previous.pullRequestIdentity != nil
        else { return nil }
        var updated = previous
        if let viewState { updated.pullRequestViewState = viewState }
        if let consumedOpenRequestID, previous.pullRequestOpenRequestID == consumedOpenRequestID {
            updated.pullRequestOpenRequestID = nil
        }
        group.replaceEntry(at: index, with: .document(updated))
        guard updated != previous,
            let layout = session.layout.replacingDocumentGroup(id: group.id, with: group)
        else { return nil }
        var session = session
        applyDocumentLayout(layout, in: &session)
        return session
    }

    static func documentTabTitle(
        fileURL: URL,
        remoteResourceIdentity: ResourceIdentity?,
        agentTranscriptIdentity: AgentTranscriptIdentity? = nil,
        branchChangesIdentity: BranchChangesIdentity? = nil,
        generatedDocumentKind: GeneratedDocumentKind? = nil, generatedDocumentTitle: String? = nil
    ) -> String {
        if generatedDocumentKind == .pullRequest {
            return generatedDocumentTitle
                ?? String(localized: "Pull Request", comment: "Fallback tab title for a read-only pull request snapshot")
        }
        // A transcript's file is named after a hash, so the filename fallback
        // below would put `8f3c…c0e1.transcript.md` on the tab pill.
        if let agentTranscriptIdentity {
            return agentTranscriptIdentity.documentTitle
        }
        // Same reason, and the identity is also the only thing that says WHICH
        // comparison the tab holds.
        if let branchChangesIdentity {
            return branchChangesIdentity.documentTitle
        }
        guard let path = remoteResourceIdentity?.path.rawValue else {
            return fileURL.lastPathComponent
        }
        guard !path.isEmpty else {
            return fileURL.lastPathComponent
        }
        let title = (path as NSString).lastPathComponent
        return title.isEmpty ? fileURL.lastPathComponent : title
    }

    /// `keepingFocus` returns a companion without moving focus from the active terminal.
    static func toggleCompanion(in session: TerminalSession, keepingFocus: Bool = false) -> (TerminalSession, PaneTab)? {
        guard var group = session.layout.firstDocumentGroup else { return nil }
        let tab: PaneTab
        let anchor: TerminalPane.ID
        let preservesBrowserSelection = group.selectedTerminal?.isBrowser == true
        let keepingFocus = keepingFocus && group.companion != nil
        if let companion = group.companion, let movingTab = group.companionTab {
            tab = movingTab
            anchor = companion.anchorPaneID
            group.companion = nil
            if !preservesBrowserSelection, !keepingFocus || group.selectedTabID != session.activePaneID { group.selectedTabID = tab.id }
        } else {
            guard session.layout.firstPane != nil, let movingTab = group.tabToShowSideBySide,
                let index = group.entries.firstIndex(where: { $0.id == movingTab.id })
            else { return nil }
            tab = movingTab
            let associated = tab.document?.associatedTerminalPaneID
            anchor =
                session.layout.splitTreePane(id: session.activePaneID)?.id
                ?? associated.flatMap { session.layout.splitTreePane(id: $0)?.id }
                ?? session.layout.firstPaneID
            let remaining = group.entries.filter { $0.id != tab.id }
            if group.selectedTabID == tab.id {
                group.selectedTabID = remaining[min(index, remaining.count - 1)].id
            }
            group.companion = DocumentGroup.Companion(tabID: tab.id, anchorPaneID: anchor, firstFraction: 0.5)
        }
        guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else { return nil }
        var updated = session
        updated.layout = layout
        if !keepingFocus {
            let browser = preservesBrowserSelection ? group.selectedTerminal : nil
            updated.activePaneID = browser?.id ?? tab.terminal?.id ?? anchor
        }
        syncSessionChromeToActivePane(&updated)
        return (updated, tab)
    }

    static func resizeCompanion(firstFraction: Double, in session: TerminalSession) -> TerminalSession? {
        guard var group = session.layout.firstDocumentGroup, var companion = group.companion,
            firstFraction.isFinite, companion.firstFraction != firstFraction.clampedSplitFraction
        else { return nil }
        companion.firstFraction = firstFraction.clampedSplitFraction
        group.companion = companion
        guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else { return nil }
        var updated = session
        updated.layout = layout
        return updated
    }

    /// Selects a document tab. If it hides the active terminal tab, the
    /// split tree supplies the active terminal.
    /// Returns `nil` when the tab does not exist or is already selected.
    static func selectDocumentTab(
        tabID: DocumentPane.ID,
        in session: TerminalSession
    ) -> TerminalSession? {
        guard var group = session.layout.firstDocumentGroup,
            group.tab(id: tabID) != nil,
            group.companion?.tabID != tabID,
            group.selectedTabID != tabID
        else {
            return nil
        }
        group.selectedTabID = tabID
        guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else {
            return nil
        }
        var session = session
        applyDocumentLayout(layout, in: &session)
        return session
    }

    /// Closes a document tab and keeps the active terminal visible.
    static func closeDocumentTab(
        tabID: DocumentPane.ID,
        in session: TerminalSession,
        focusSuccessor: Bool,
        now: Date
    ) -> TerminalSession? {
        guard var group = session.layout.firstDocumentGroup,
            let index = group.entries.firstIndex(where: { $0.id == tabID && $0.document != nil })
        else {
            return nil
        }
        var session = session

        let originalSelection = group.selectedTabID
        let anchor = group.companion.flatMap { $0.tabID == tabID ? $0.anchorPaneID : nil }
        group.removeEntry(at: index)
        guard !group.entries.isEmpty else {
            guard let layout = session.layout.removingDocumentGroup(id: group.id) else {
                return nil
            }
            applyDocumentLayout(layout, in: &session)
            return session
        }

        guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else {
            return nil
        }
        applyDocumentLayout(layout, in: &session)
        if focusSuccessor,
            let paneID = anchor ?? (originalSelection == tabID ? group.selectedTerminal?.id : nil)
        {
            session.activePaneID = paneID
            syncSessionChromeToActivePane(&session)
        }
        return session
    }

    /// Navigates a tab in place, or selects an existing tab for the target file.
    static func replaceDocumentTab(
        tabID: DocumentPane.ID,
        fileURL: URL,
        in session: TerminalSession
    ) -> TerminalSession? {
        let normalizedURL = fileURL.standardizedFileURL
        guard var group = session.layout.firstDocumentGroup,
            let index = group.entries.firstIndex(where: { $0.id == tabID && $0.document != nil }),
            // Not `isReadOnlySnapshot`: a tab with durable provenance of either
            // kind may not be navigated to a different file, or its stored
            // identity would go on describing a document it no longer shows.
            let original = group.entries[index].document, original.isEditable
        else {
            return nil
        }
        var session = session

        if let existing = group.tab(forNormalizedURL: normalizedURL), existing.id != tabID {
            group.removeEntry(at: index)
            if group.companion?.tabID != existing.id { group.selectedTabID = existing.id }
            guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else {
                return nil
            }
            applyDocumentLayout(layout, in: &session)
            return session
        }

        var tab = original
        tab.fileURL = normalizedURL
        tab.title = normalizedURL.lastPathComponent
        tab.remoteResourceIdentity = nil
        tab.agentTranscriptIdentity = nil
        // Unreachable while `isEditable` gates this function — a tab with any
        // provenance is refused above. Cleared anyway, beside its siblings, so
        // the invariant "a navigated tab carries no stale provenance" is
        // visible here rather than inferred from a guard forty lines up.
        tab.branchChangesIdentity = nil
        tab.generatedDocumentKind = nil
        group.replaceEntry(at: index, with: .document(tab))
        guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else {
            return nil
        }
        applyDocumentLayout(layout, in: &session)
        return session
    }

    /// Replaces the rendered comparison held by one branch-changes tab.
    ///
    /// This is separate from file-browser navigation because generated tabs
    /// are deliberately read-only. Refresh is allowed to move that tab between
    /// awesoMux-owned cache slots while preserving its durable id and terminal
    /// association. A slot already open in another tab folds into the tab that
    /// asked for Refresh so the action never creates duplicate documents.
    static func replaceBranchChangesTab(
        tabID: DocumentPane.ID,
        fileURL: URL,
        identity: BranchChangesIdentity,
        in session: TerminalSession
    ) -> (session: TerminalSession, comparisonChanged: Bool)? {
        let normalizedURL = fileURL.standardizedFileURL
        guard var group = session.layout.firstDocumentGroup,
            let index = group.entries.firstIndex(where: { $0.id == tabID && $0.document != nil }),
            let previous = group.entries[index].document, previous.generatedDocumentKind == .branchChanges
        else {
            return nil
        }

        let comparisonChanged =
            previous.fileURL.standardizedFileURL != normalizedURL
            || previous.branchChangesIdentity != identity

        let removedSelection =
            group.selectedTab.flatMap {
                $0.id != tabID && $0.fileURL.standardizedFileURL == normalizedURL ? $0.id : nil
            } != nil
        group.entries.removeAll {
            $0.id != tabID && $0.document?.fileURL.standardizedFileURL == normalizedURL
        }
        guard let refreshedIndex = group.entries.firstIndex(where: { $0.id == tabID && $0.document != nil }) else {
            return nil
        }

        var refreshed = previous
        refreshed.fileURL = normalizedURL
        refreshed.title = identity.documentTitle
        refreshed.remoteResourceIdentity = nil
        refreshed.agentTranscriptIdentity = nil
        refreshed.branchChangesIdentity = identity
        refreshed.generatedDocumentKind = .branchChanges
        group.replaceEntry(at: refreshedIndex, with: .document(refreshed))

        if removedSelection, group.companion?.tabID != tabID {
            group.selectedTabID = tabID
        }

        guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else {
            return nil
        }
        var session = session
        applyDocumentLayout(layout, in: &session)
        return (session, comparisonChanged)
    }

    static func applyDocumentLayout(_ layout: TerminalPaneLayout, in session: inout TerminalSession) {
        session.layout = layout
        if !session.layout.visiblePaneIDs.contains(session.activePaneID) {
            session.activePaneID = session.layout.firstPaneID
            syncSessionChromeToActivePane(&session)
        }
    }
}
