import AwesoMuxBridgeProtocol
import Foundation

struct PaneLayoutReducer: Sendable {
    struct RecycleResult: Sendable {
        var session: TerminalSession
        var discardedPaneID: TerminalPane.ID
    }

    /// How far apart two revisions of the same pane are, for the two decisions
    /// that have to agree about it: whether `updatePane` produced anything at
    /// all, and whether `SessionStore` publishes `groups` for it.
    enum PaneChangeKind: Sendable {
        case unchanged
        /// Only chrome text moved, so the write can route to the live-title
        /// channel instead of invalidating the app.
        case displayOnly
        /// A field with runtime behaviour behind it moved, so consumers that are
        /// not on the live-title channel have to be told.
        case durable
    }

    /// Use one classification for both the reducer and the publish decision.
    /// `TerminalPane ==` compares a render-only subset and misses live-title
    /// and connection-health changes. An omitted field can be dropped as
    /// unchanged or ride a title write without publishing `groups`. Cover new
    /// `updatePane` fields in `PaneChangeClassificationTests`.
    static func paneChangeKind(from old: TerminalPane, to new: TerminalPane) -> PaneChangeKind {
        if new.workingDirectory != old.workingDirectory
            || new.remoteHost != old.remoteHost
            || new.remoteSSHTarget != old.remoteSSHTarget
            || new.remoteFileContext != old.remoteFileContext
            || new.hasConsumedManagedSSHWorkspaceOffer != old.hasConsumedManagedSSHWorkspaceOffer
            || new.pendingRemoteSSHTarget != old.pendingRemoteSSHTarget
            || new.hasObservedPendingRemoteSSHProcess != old.hasObservedPendingRemoteSSHProcess
            || new.hasObservedRemoteSSHLogin != old.hasObservedRemoteSSHLogin
            || new.remoteWorkingDirectory != old.remoteWorkingDirectory
            || new.remoteConnectionHealth != old.remoteConnectionHealth
            || new.remoteForegroundLivenessSnapshot != old.remoteForegroundLivenessSnapshot
            || new.progressReport != old.progressReport
        {
            return .durable
        }
        if new.title != old.title || new.liveTerminalTitle != old.liveTerminalTitle {
            return .displayOnly
        }
        return .unchanged
    }

    /// Seeds a fresh pane from the live title, never a pinned custom title.
    private static func freshPaneSeedTitle(from source: TerminalPane) -> String {
        if !source.isBrowser, let live = source.liveTerminalTitle, !live.isEmpty {
            return live
        }
        guard source.isBrowser || source.isTitleUserEdited else {
            return source.title
        }
        let basename = (source.workingDirectory as NSString).lastPathComponent
        return basename.isEmpty ? source.workingDirectory : basename
    }

    static func splitActivePane(
        in session: TerminalSession,
        orientation: TerminalSplitOrientation,
        now: Date,
        workingDirectory: String? = nil
    ) -> (session: TerminalSession, newPaneID: TerminalPane.ID)? {
        splitPane(
            in: session, anchor: nil, on: orientation == .vertical ? .right : .down, now: now,
            workingDirectory: workingDirectory)
    }

    static func splitPane(
        in session: TerminalSession,
        anchor: TerminalPane.ID?,
        on edge: PaneMoveEdge,
        now: Date,
        workingDirectory: String? = nil,
        preserveFocus: Bool = false,
        browserTarget: String? = nil
    ) -> (session: TerminalSession, newPaneID: TerminalPane.ID)? {
        var session = session
        guard let activePane = session.layout.pane(id: anchor ?? session.activePaneID),
            browserTarget == nil || !activePane.isBrowser
        else {
            return nil
        }

        let newPane = TerminalPane(
            title: browserTarget == nil
                ? workingDirectory.map { ($0 as NSString).lastPathComponent } ?? Self.freshPaneSeedTitle(from: activePane)
                : TerminalPane.browserTitle,
            workingDirectory: workingDirectory ?? activePane.workingDirectory,
            lastAgentStateChangeAt: now,
            executionPlan: activePane.isBrowser ? .local : activePane.executionPlan.forNewSibling(),
            isBrowser: browserTarget != nil,
            browserOrigin: browserTarget
        )

        // `.done` outranks `.idle`, so clear stale completion before adding a
        // fresh shell sibling. Live running/error states stay visible.
        var splitOffPane = activePane
        if splitOffPane.agentExecutionState == .done {
            splitOffPane.agentExecutionState = .idle
            splitOffPane.lastAgentStateChangeAt = now
        }

        let group = session.layout.firstDocumentGroup.flatMap { group -> DocumentGroup? in
            guard let index = group.entries.firstIndex(where: { $0.terminal?.id == activePane.id }) else { return nil }
            var group = group
            group.replaceEntry(at: index, with: .terminal(splitOffPane))
            return group
        }
        let source = group.map(TerminalPaneLayout.documentGroup) ?? .pane(splitOffPane)
        let replacement = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: edge.orientation,
                first: edge.placesMovedPaneFirst ? .pane(newPane) : source,
                second: edge.placesMovedPaneFirst ? source : .pane(newPane)
            )
        )

        let updatedLayout: TerminalPaneLayout?
        if let group {
            updatedLayout = session.layout.replacingDocumentGroup(id: group.id, with: replacement)
        } else {
            updatedLayout = session.layout.replacingPane(id: activePane.id, with: replacement)
        }
        guard let layout = updatedLayout else { return nil }

        let releasingLonePaneTitle = preserveFocus && session.layout.paneCount == 1
        session.layout = layout.resizingAfterPaneCountChange(from: session.layout)
        if !preserveFocus { session.activePaneID = newPane.id }
        // Re-sync chrome for the transition out of the lone-pane carve-out: a
        // pinned lone pane owns the workspace title, but the moment it gains a
        // sibling the title must revert to the live-derived
        // name. Synchronize with whichever pane now owns focus.
        syncSessionChromeToActivePane(&session, releasingLonePaneTitle: releasingLonePaneTitle)
        return (session, newPane.id)
    }

    static func openTerminalTab(
        in session: TerminalSession,
        now: Date,
        local: Bool = false,
        isBrowser: Bool = false,
        sourcePaneID: TerminalPane.ID? = nil
    ) -> (session: TerminalSession, newPaneID: TerminalPane.ID)? {
        let active = session.layout.pane(id: sourcePaneID ?? session.activePaneID)
        guard let source = active?.isBrowser == false ? active : session.panes.first(where: { !$0.isBrowser }) ?? active else {
            return nil
        }
        guard !isBrowser || (!source.isBrowser && source.id == active?.id && source.executionPlan == .local && source.remoteHost == nil)
        else { return nil }
        let workingDirectory = local ? "~" : source.workingDirectory
        let pane = TerminalPane(
            title: isBrowser ? TerminalPane.browserTitle : (local ? (workingDirectory as NSString).lastPathComponent : freshPaneSeedTitle(from: source)),
            workingDirectory: workingDirectory,
            lastAgentStateChangeAt: now,
            executionPlan: local || source.isBrowser ? .local : source.executionPlan.forNewSibling(),
            isBrowser: isBrowser
        )
        var session = session
        if var group = session.layout.firstDocumentGroup {
            group.entries.append(.terminal(pane))
            group.selectedTabID = pane.id
            group.browserSourcePaneID = nil
            guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else { return nil }
            session.layout = layout
        } else {
            let group = DocumentGroup(entries: [.terminal(pane)], selectedTabID: pane.id)
            let split = TerminalPaneLayout.split(
                TerminalSplit(orientation: .vertical, first: .pane(source), second: .documentGroup(group), firstFraction: 0.6)
            )
            guard let layout = session.layout.replacingPane(id: source.id, with: split) else { return nil }
            session.layout = layout
        }
        session.activePaneID = pane.id
        syncSessionChromeToActivePane(&session)
        return (session, pane.id)
    }

    static func openFileBrowser(in session: TerminalSession) -> TerminalSession? {
        guard session.layout.firstDocumentGroup == nil,
            let activePane = session.activePane,
            ExecutionContext(plan: activePane.executionPlan)
                .capability(.inspectLocalFilesystem).isAllowed
        else {
            return nil
        }
        var session = session
        session.layout = .split(
            TerminalSplit(
                orientation: .vertical,
                first: session.layout,
                second: .documentGroup(DocumentGroup(browsingFrom: activePane.id)),
                firstFraction: 0.6
            ))
        return session
    }

    static func closeFileBrowser(in session: TerminalSession) -> TerminalSession? {
        guard let group = session.layout.firstDocumentGroup,
            group.isBrowserOnly,
            let layout = session.layout.removingDocumentGroup(id: group.id)
        else {
            return nil
        }
        var session = session
        applyDocumentLayout(layout, in: &session)
        return session
    }

    /// Opens or selects a document tab without moving terminal focus.
    /// Explicit PR reopening adopts its incoming live source pane. Other live
    /// associations are preserved; dead ones may heal for send/stage.
    static func openDocumentTab(
        fileURL: URL,
        associatedTerminalPaneID: TerminalPane.ID?,
        remoteResourceIdentity: ResourceIdentity? = nil,
        remoteReadPolicy: RemoteDocumentReadPolicy = .declaredIdentity,
        agentTranscriptIdentity: AgentTranscriptIdentity? = nil,
        branchChangesIdentity: BranchChangesIdentity? = nil,
        generatedDocumentKind: GeneratedDocumentKind? = nil,
        generatedDocumentTitle: String? = nil,
        in session: TerminalSession,
        now: Date,
        selectingNewTab: Bool = true
    ) -> (session: TerminalSession, newTabID: DocumentPane.ID)? {
        let normalizedURL = fileURL.standardizedFileURL
        let liveIncomingAssociation = associatedTerminalPaneID.flatMap {
            session.layout.pane(id: $0)?.id
        }
        let title = documentTabTitle(
            fileURL: normalizedURL,
            remoteResourceIdentity: remoteResourceIdentity,
            agentTranscriptIdentity: agentTranscriptIdentity,
            branchChangesIdentity: branchChangesIdentity,
            generatedDocumentKind: generatedDocumentKind, generatedDocumentTitle: generatedDocumentTitle
        )
        var session = session

        if let group = session.layout.firstDocumentGroup {
            var group = group
            let matchingTab: DocumentPane?
            if let remoteResourceIdentity {
                matchingTab = group.tab(forRemoteResource: remoteResourceIdentity)
            } else {
                matchingTab =
                    group.tab(forNormalizedURL: normalizedURL)
                    ?? group.tabs.first(where: {
                        $0.fileURL.standardizedFileURL == normalizedURL
                            && $0.remoteResourceIdentity != nil
                    })
            }
            if var existing = matchingTab {
                var changed = false
                let effectiveReadPolicy = existing.remoteReadPolicy.preservingRestriction(of: remoteReadPolicy)
                if existing.remoteReadPolicy != effectiveReadPolicy {
                    existing.remoteReadPolicy = effectiveReadPolicy
                    if let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                        group.replaceEntry(at: index, with: .document(existing))
                    }
                    changed = true
                }
                let storedAssociationIsDead =
                    existing.associatedTerminalPaneID
                    .map { session.layout.pane(id: $0) == nil } ?? true
                if storedAssociationIsDead || generatedDocumentKind == .pullRequest,
                    let incoming = liveIncomingAssociation,
                    incoming != existing.associatedTerminalPaneID
                {
                    existing.associatedTerminalPaneID = incoming
                    if let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                        group.replaceEntry(at: index, with: .document(existing))
                    }
                    changed = true
                }
                // Reopening a cache file through a local path must preserve its
                // typed remote provenance. Remote matches were already selected
                // by exact identity, so no incoming open may retarget a tab.
                let effectiveIdentity =
                    existing.remoteResourceIdentity
                    ?? remoteResourceIdentity
                // Same direction as the remote rule above, for the same reason:
                // backfill provenance a tab lacks, never retarget provenance it
                // already has. Re-rendering a session writes the same cache
                // path, so a matching tab is the same session by construction.
                let effectiveTranscriptIdentity =
                    existing.agentTranscriptIdentity
                    ?? agentTranscriptIdentity
                // Same direction again. Re-rendering a branch diff writes the
                // same cache path, so a matching tab is the same comparison by
                // construction.
                let effectiveBranchChangesIdentity =
                    existing.branchChangesIdentity
                    ?? branchChangesIdentity
                let effectiveTitle = documentTabTitle(
                    fileURL: normalizedURL,
                    remoteResourceIdentity: effectiveIdentity,
                    agentTranscriptIdentity: effectiveTranscriptIdentity,
                    branchChangesIdentity: effectiveBranchChangesIdentity,
                    generatedDocumentKind: existing.generatedDocumentKind ?? generatedDocumentKind,
                    generatedDocumentTitle: generatedDocumentTitle ?? existing.title
                )
                if existing.remoteResourceIdentity != effectiveIdentity {
                    existing.remoteResourceIdentity = effectiveIdentity
                    if let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                        group.replaceEntry(at: index, with: .document(existing))
                    }
                    changed = true
                }
                if existing.agentTranscriptIdentity != effectiveTranscriptIdentity {
                    existing.agentTranscriptIdentity = effectiveTranscriptIdentity
                    if effectiveTranscriptIdentity != nil {
                        existing.generatedDocumentKind = .agentTranscript
                    }
                    if let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                        group.replaceEntry(at: index, with: .document(existing))
                    }
                    changed = true
                }
                if existing.branchChangesIdentity != effectiveBranchChangesIdentity {
                    existing.branchChangesIdentity = effectiveBranchChangesIdentity
                    if effectiveBranchChangesIdentity != nil {
                        existing.generatedDocumentKind = .branchChanges
                    }
                    if let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                        group.replaceEntry(at: index, with: .document(existing))
                    }
                    changed = true
                }
                if existing.generatedDocumentKind == nil, let generatedDocumentKind {
                    existing.generatedDocumentKind = generatedDocumentKind
                    if let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                        group.replaceEntry(at: index, with: .document(existing))
                    }
                    changed = true
                }
                if existing.title != effectiveTitle {
                    existing.title = effectiveTitle
                    if let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                        group.replaceEntry(at: index, with: .document(existing))
                    }
                    changed = true
                }
                if remoteResourceIdentity != nil,
                    existing.fileURL.standardizedFileURL != normalizedURL
                {
                    existing.fileURL = normalizedURL
                    if let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                        group.replaceEntry(at: index, with: .document(existing))
                    }
                    changed = true
                }
                if selectingNewTab, group.selectedTabID != existing.id, group.companion?.tabID != existing.id {
                    group.selectedTabID = existing.id
                    changed = true
                }
                guard changed else {
                    return (session, existing.id)
                }
                guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else {
                    return nil
                }
                applyDocumentLayout(layout, in: &session)
                return (session, existing.id)
            }

            let tab = DocumentPane(
                fileURL: normalizedURL,
                title: title,
                associatedTerminalPaneID: liveIncomingAssociation,
                remoteResourceIdentity: remoteResourceIdentity,
                remoteReadPolicy: remoteReadPolicy,
                agentTranscriptIdentity: agentTranscriptIdentity,
                branchChangesIdentity: branchChangesIdentity,
                generatedDocumentKind: generatedDocumentKind
            )
            group.entries.append(.document(tab))
            if group.selectedTabID == nil || selectingNewTab {
                group.selectedTabID = tab.id
            }
            group.browserSourcePaneID = nil
            guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else {
                return nil
            }
            applyDocumentLayout(layout, in: &session)
            return (session, tab.id)
        }

        let tab = DocumentPane(
            fileURL: normalizedURL,
            title: title,
            associatedTerminalPaneID: liveIncomingAssociation,
            remoteResourceIdentity: remoteResourceIdentity,
            remoteReadPolicy: remoteReadPolicy,
            agentTranscriptIdentity: agentTranscriptIdentity,
            branchChangesIdentity: branchChangesIdentity,
            generatedDocumentKind: generatedDocumentKind
        )
        session.layout = .split(
            TerminalSplit(
                orientation: .vertical,
                first: session.layout,
                second: .documentGroup(DocumentGroup(tabs: [tab], selectedTabID: tab.id)),
                firstFraction: 0.6
            ))
        return (session, tab.id)
    }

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
            if (selectingNewTab || group.selectedTabID == nil), group.companion?.tabID != tab.id {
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
        if preservesBrowserSelection, let browser = group.selectedTerminal {
            updated.activePaneID = browser.id
        } else if !keepingFocus {
            updated.activePaneID = tab.terminal?.id ?? anchor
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

    private static func applyDocumentLayout(_ layout: TerminalPaneLayout, in session: inout TerminalSession) {
        session.layout = layout
        if !session.layout.visiblePaneIDs.contains(session.activePaneID) {
            session.activePaneID = session.layout.firstPaneID
            syncSessionChromeToActivePane(&session)
        }
    }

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

    // MARK: - Move and swap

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

    static func updatePane(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        title: String?,
        workingDirectory: String?,
        progressReport: TerminalProgressReport? = nil,
        localHostnames: Set<String>,
        localShellOwnsTerminal: @autoclosure () -> Bool = false
    ) -> TerminalSession? {
        var session = session
        guard var pane = session.layout.pane(id: paneID), !pane.isBrowser else {
            return nil
        }

        // Terminals may re-emit identical OSC title/cwd reports every frame.
        // Keep a snapshot so redundant reports do not rebuild the layout.
        let originalPane = pane
        let validatedLocalWorkingDirectory: String?
        switch pane.executionPlan {
        case .local:
            validatedLocalWorkingDirectory = workingDirectory.flatMap {
                WorkingDirectoryValidator.validatedReportedDirectory($0)
            }
        case .ssh:
            validatedLocalWorkingDirectory = nil
        }

        if let title {
            let sanitized = SessionStoreText.sanitizedTitle(title)
            if !sanitized.isEmpty {
                // Cache the live title even while the display title is frozen.
                pane.liveTerminalTitle = sanitized

                if case let .remote(host) = RemoteSessionDetector.detect(
                    title: sanitized,
                    localNames: localHostnames
                ) {
                    let directoryBasename = SessionStoreText.sanitizedTitle(
                        ((validatedLocalWorkingDirectory ?? pane.workingDirectory) as NSString)
                            .lastPathComponent
                    )
                    // A directory basename can look exactly like user@host; it is
                    // not new remote evidence. A canonicalized symlink's basename
                    // can differ from its original-path title. Neither is a prompt
                    // title while an idle local shell owns the terminal: no SSH
                    // client is running, so the host is a stale or unresolved
                    // local name. Probed last; it reads process state.
                    let isLocalTitle =
                        pane.executionPlan == .local
                        && (sanitized == directoryBasename || localShellOwnsTerminal())
                    if !isLocalTitle {
                        let confirmsDeclaredHost =
                            originalPane.remoteHost == nil
                            && originalPane.executionPlan.remoteTarget.map {
                                RemoteWorkingDirectoryValidator.hostsMatch($0.host, host)
                            } == true
                        if originalPane.remoteHost?.caseInsensitiveCompare(host) != .orderedSame,
                            !confirmsDeclaredHost
                        {
                            pane.remoteWorkingDirectory = nil
                        }
                        if pane.executionPlan == .local, originalPane.remoteHost?.caseInsensitiveCompare(host) != .orderedSame {
                            pane.remoteFileContext = nil
                        }
                        pane.remoteHost = host
                        if let pendingTarget = pane.pendingRemoteSSHTarget {
                            pane.remoteFileContext = nil
                            pane.remoteSSHTarget = pendingTarget
                            // Same connection: an offer already answered from the
                            // titleless notice must not return as a sheet.
                            pane.pendingRemoteSSHTarget = nil
                            pane.hasObservedPendingRemoteSSHProcess = false
                            pane.hasObservedRemoteSSHLogin = false
                        } else if originalPane.remoteHost != host {
                            pane.remoteSSHTarget = nil
                            pane.hasConsumedManagedSSHWorkspaceOffer = false
                        }
                    }
                    if pane.remoteHost != nil {
                        if pane.remoteConnectionHealth != .active {
                            pane.remoteForegroundLivenessSnapshot = nil
                        }
                        pane.remoteConnectionHealth = .active
                    }
                }

                if !pane.isTitleUserEdited {
                    pane.title = sanitized
                }
            }
        }

        if let workingDirectory {
            switch pane.executionPlan {
            case .ssh:
                if let remoteDirectory = RemoteWorkingDirectoryValidator.validatedReportedDirectory(
                    workingDirectory
                ) {
                    pane.remoteWorkingDirectory = remoteDirectory
                }
            case .local:
                guard pane.pendingRemoteSSHTarget == nil else { break }
                if let localDirectory = validatedLocalWorkingDirectory {
                    pane.workingDirectory = localDirectory
                    if originalPane.remoteHost != nil || originalPane.remoteSSHTarget != nil
                        || originalPane.hasObservedPendingRemoteSSHProcess
                    {
                        pane.remoteFileContext = nil
                    }
                    pane.remoteHost = nil
                    pane.remoteSSHTarget = nil
                    pane.hasConsumedManagedSSHWorkspaceOffer = false
                    pane.pendingRemoteSSHTarget = nil
                    pane.hasObservedPendingRemoteSSHProcess = false
                    pane.hasObservedRemoteSSHLogin = false
                    pane.remoteWorkingDirectory = nil
                    pane.remoteConnectionHealth = .active
                    pane.remoteForegroundLivenessSnapshot = nil
                }
            }
        }

        if let progressReport {
            // OSC 9;4 carries no source/PID, so same-pane reports are
            // last-write-wins.
            pane.progressReport = progressReport.isVisible ? progressReport : nil
        }

        guard paneChangeKind(from: originalPane, to: pane) != .unchanged else {
            return nil
        }

        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }

        session.layout = layout
        if session.activePaneID == paneID {
            syncSessionChromeToActivePane(&session)
        }
        return session
    }

    static func noteSubmittedCommand(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        command: String,
        submittedFromLocalShell: Bool = false
    ) -> TerminalSession? {
        var session = session
        guard var pane = session.layout.pane(id: paneID) else {
            return nil
        }

        let mayReplaceRuntimeObservation =
            submittedFromLocalShell && pane.executionPlan == .local
            && !pane.hasObservedPendingRemoteSSHProcess
            && pane.remoteHost == nil
            && pane.remoteSSHTarget == nil
            && !pane.hasConsumedManagedSSHWorkspaceOffer
        let hadRuntimeObservation =
            pane.remoteHost != nil
            || pane.remoteSSHTarget != nil
            || pane.pendingRemoteSSHTarget != nil
            || pane.hasConsumedManagedSSHWorkspaceOffer
        let hadFileContext = pane.remoteFileContext != nil
        if mayReplaceRuntimeObservation {
            if hadRuntimeObservation || RemoteSSHCommandTarget.isSSHCommand(command) {
                pane.remoteFileContext = nil
            }
            pane.remoteHost = nil
            pane.remoteSSHTarget = nil
            pane.pendingRemoteSSHTarget = nil
            pane.hasObservedPendingRemoteSSHProcess = false
            pane.hasObservedRemoteSSHLogin = false
            pane.hasConsumedManagedSSHWorkspaceOffer = false
            pane.remoteWorkingDirectory = nil
            pane.remoteConnectionHealth = .active
            pane.remoteForegroundLivenessSnapshot = nil
        }
        guard RemoteSSHCommandTarget.isSSHCommand(command) else {
            guard mayReplaceRuntimeObservation, hadRuntimeObservation,
                let layout = session.layout.replacingPane(id: paneID, with: .pane(pane))
            else { return nil }
            session.layout = layout
            return session
        }
        let target = RemoteSSHCommandTarget.parseManagedWorkspaceOffer(command)
        guard
            mayReplaceRuntimeObservation
                || (pane.remoteHost == nil && pane.pendingRemoteSSHTarget == nil)
        else { return nil }
        guard target != nil else {
            guard mayReplaceRuntimeObservation, hadRuntimeObservation || hadFileContext,
                let layout = session.layout.replacingPane(id: paneID, with: .pane(pane))
            else {
                return nil
            }
            session.layout = layout
            return session
        }
        pane.pendingRemoteSSHTarget = target
        pane.hasObservedPendingRemoteSSHProcess = false
        pane.hasObservedRemoteSSHLogin = false

        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        return session
    }

    static func recordRecentTerminalLink(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        value: String
    ) -> TerminalSession? {
        guard var pane = session.layout.pane(id: paneID), pane.recentLinks.record(value) else {
            return nil
        }
        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        return session
    }

    /// Pins a user/programmatic custom title on a pane and freezes it against
    /// the live terminal title. Returns nil if the pane is absent or the title
    /// sanitizes to empty (callers treat empty as "reset" via `resetPaneTitle`).
    ///
    /// Calls `syncSessionChromeToActivePane` when the renamed pane is active so
    /// the workspace title refreshes immediately. In a split, sync reads the
    /// pane's `liveTerminalTitle`, never its custom `title`, so the custom name
    /// can't leak into the workspace title (pane titles stay independent of
    /// the workspace title). On a LONE pane the pin deliberately becomes the
    /// workspace title — see the lone-pane carve-out in sync.
    static func renamePane(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        title: String
    ) -> TerminalSession? {
        let sanitized = SessionStoreText.sanitizedTitle(title)
        guard !sanitized.isEmpty,
            var pane = session.layout.pane(id: paneID)
        else {
            return nil
        }

        pane.title = sanitized
        pane.isTitleUserEdited = true

        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        if session.activePaneID == paneID {
            syncSessionChromeToActivePane(&session)
        }
        return session
    }

    /// Unpins a custom pane title and re-adopts the live title when available.
    static func resetPaneTitle(
        in session: TerminalSession,
        paneID: TerminalPane.ID
    ) -> TerminalSession? {
        guard var pane = session.layout.pane(id: paneID),
            pane.isTitleUserEdited
        else {
            return nil
        }

        pane.isTitleUserEdited = false
        if let live = pane.liveTerminalTitle, !live.isEmpty {
            pane.title = live
        } else {
            let basename = (pane.workingDirectory as NSString).lastPathComponent
            pane.title = basename.isEmpty ? pane.workingDirectory : basename
        }

        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        if session.activePaneID == paneID {
            syncSessionChromeToActivePane(&session)
        }
        return session
    }

    /// Clears stale agent chrome without touching pane title, cwd, or color.
    static func resetPaneAgentChromeToShell(
        in session: TerminalSession,
        paneID: TerminalPane.ID
    ) -> TerminalSession? {
        guard var pane = session.layout.pane(id: paneID) else {
            return nil
        }

        pane.remoteFileContext = nil
        pane.agentKind = .shell
        pane.agentKindIsRuntimeEstablished = false
        pane.agentExecutionState = AgentKind.shell.initialSessionState.executionState ?? .idle
        pane.attentionReason = nil
        pane.progressReport = nil

        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        return session
    }

    static func setPaneColor(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        color: PaneColor?
    ) -> TerminalSession? {
        guard var pane = session.layout.pane(id: paneID), pane.color != color else {
            return nil
        }
        pane.color = color
        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        return session
    }

    private static func syncSessionChromeToActivePane(_ session: inout TerminalSession, releasingLonePaneTitle: Bool = false) {
        guard let activePane = session.activePane else {
            return
        }

        // A user-renamed workspace wins. Otherwise follow the active pane's
        // live title. A lone pane has no title bar, so only the workspace bar
        // can show its pinned title, including agent renames.
        if !session.isTitleUserEdited, !activePane.isBrowser {
            if session.layout.paneCount == 1, activePane.isTitleUserEdited {
                session.title = activePane.title
            } else if let live = activePane.liveTerminalTitle {
                session.title = live
            } else if !activePane.isTitleUserEdited {
                session.title = activePane.title
            } else if releasingLonePaneTitle {
                session.title = freshPaneSeedTitle(from: activePane)
            }
        }
        session.workingDirectory = activePane.workingDirectory
    }
}
