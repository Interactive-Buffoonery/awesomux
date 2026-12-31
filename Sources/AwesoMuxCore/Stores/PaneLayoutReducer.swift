import AwesoMuxBridgeProtocol
import Foundation

struct PaneLayoutReducer: Sendable {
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
        let request = DocumentRequest(
            normalizedURL: fileURL.standardizedFileURL,
            liveIncomingAssociation: associatedTerminalPaneID.flatMap { session.layout.pane(id: $0)?.id },
            remoteResourceIdentity: remoteResourceIdentity,
            remoteReadPolicy: remoteReadPolicy,
            agentTranscriptIdentity: agentTranscriptIdentity,
            branchChangesIdentity: branchChangesIdentity,
            generatedDocumentKind: generatedDocumentKind,
            generatedDocumentTitle: generatedDocumentTitle
        )
        var session = session
        guard var group = session.layout.firstDocumentGroup else {
            let tab = request.makeTab()
            session.layout = .split(
                TerminalSplit(
                    orientation: .vertical,
                    first: session.layout,
                    second: .documentGroup(DocumentGroup(tabs: [tab], selectedTabID: tab.id)),
                    firstFraction: 0.6
                ))
            return (session, tab.id)
        }

        let tabID: DocumentPane.ID
        if let existing = request.match(in: group) {
            let updated = request.reopen(existing, in: session)
            let select = selectingNewTab && group.selectedTabID != existing.id && group.companion?.tabID != existing.id
            guard updated != existing || select else { return (session, existing.id) }
            if updated != existing, let index = group.entries.firstIndex(where: { $0.id == existing.id }) {
                group.replaceEntry(at: index, with: .document(updated))
            }
            if select { group.selectedTabID = existing.id }
            tabID = existing.id
        } else {
            let tab = request.makeTab()
            group.entries.append(.document(tab))
            if group.selectedTabID == nil || selectingNewTab {
                group.selectedTabID = tab.id
            }
            group.browserSourcePaneID = nil
            tabID = tab.id
        }
        guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else {
            return nil
        }
        applyDocumentLayout(layout, in: &session)
        return (session, tabID)
    }

    private struct DocumentRequest {
        let normalizedURL: URL
        let liveIncomingAssociation: TerminalPane.ID?
        let remoteResourceIdentity: ResourceIdentity?
        let remoteReadPolicy: RemoteDocumentReadPolicy
        let agentTranscriptIdentity: AgentTranscriptIdentity?
        let branchChangesIdentity: BranchChangesIdentity?
        let generatedDocumentKind: GeneratedDocumentKind?
        let generatedDocumentTitle: String?

        func match(in group: DocumentGroup) -> DocumentPane? {
            if let remoteResourceIdentity {
                return group.tab(forRemoteResource: remoteResourceIdentity)
            }
            return group.tab(forNormalizedURL: normalizedURL)
                ?? group.tabs.first(where: {
                    $0.fileURL.standardizedFileURL == normalizedURL && $0.remoteResourceIdentity != nil
                })
        }

        func makeTab() -> DocumentPane {
            let title = PaneLayoutReducer.documentTabTitle(
                fileURL: normalizedURL,
                remoteResourceIdentity: remoteResourceIdentity,
                agentTranscriptIdentity: agentTranscriptIdentity,
                branchChangesIdentity: branchChangesIdentity,
                generatedDocumentKind: generatedDocumentKind, generatedDocumentTitle: generatedDocumentTitle
            )
            return DocumentPane(
                fileURL: normalizedURL,
                title: title,
                associatedTerminalPaneID: liveIncomingAssociation,
                remoteResourceIdentity: remoteResourceIdentity,
                remoteReadPolicy: remoteReadPolicy,
                agentTranscriptIdentity: agentTranscriptIdentity,
                branchChangesIdentity: branchChangesIdentity,
                generatedDocumentKind: generatedDocumentKind
            )
        }

        func reopen(_ existing: DocumentPane, in session: TerminalSession) -> DocumentPane {
            var tab = existing
            tab.remoteReadPolicy = existing.remoteReadPolicy.preservingRestriction(of: remoteReadPolicy)
            let storedAssociationIsDead = existing.associatedTerminalPaneID.map { session.layout.pane(id: $0) == nil } ?? true
            if storedAssociationIsDead || generatedDocumentKind == .pullRequest, let liveIncomingAssociation {
                tab.associatedTerminalPaneID = liveIncomingAssociation
            }
            // Cache paths can be reopened locally. Backfill missing provenance
            // without retargeting a tab that already has a typed identity.
            tab.remoteResourceIdentity = existing.remoteResourceIdentity ?? remoteResourceIdentity
            tab.agentTranscriptIdentity = existing.agentTranscriptIdentity ?? agentTranscriptIdentity
            tab.branchChangesIdentity = existing.branchChangesIdentity ?? branchChangesIdentity
            tab.title = PaneLayoutReducer.documentTabTitle(
                fileURL: normalizedURL,
                remoteResourceIdentity: tab.remoteResourceIdentity,
                agentTranscriptIdentity: tab.agentTranscriptIdentity,
                branchChangesIdentity: tab.branchChangesIdentity,
                generatedDocumentKind: existing.generatedDocumentKind ?? generatedDocumentKind,
                generatedDocumentTitle: generatedDocumentTitle ?? existing.title
            )
            if tab.agentTranscriptIdentity != existing.agentTranscriptIdentity {
                tab.generatedDocumentKind = .agentTranscript
            }
            if tab.branchChangesIdentity != existing.branchChangesIdentity {
                tab.generatedDocumentKind = .branchChanges
            }
            if tab.generatedDocumentKind == nil { tab.generatedDocumentKind = generatedDocumentKind }
            if remoteResourceIdentity != nil, existing.fileURL.standardizedFileURL != normalizedURL {
                tab.fileURL = normalizedURL
            }
            return tab
        }
    }
}

extension PaneLayoutReducer {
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
        let validatedLocalWorkingDirectory =
            pane.executionPlan == .local
            ? workingDirectory.flatMap { WorkingDirectoryValidator.validatedReportedDirectory($0) }
            : nil

        if let title {
            let sanitized = SessionStoreText.sanitizedTitle(title)
            if !sanitized.isEmpty {
                // Cache the live title even while the display title is frozen.
                pane.liveTerminalTitle = sanitized

                updateRemoteHost(
                    in: &pane, title: sanitized, localHostnames: localHostnames,
                    validatedLocalWorkingDirectory: validatedLocalWorkingDirectory,
                    localShellOwnsTerminal: localShellOwnsTerminal
                )

                if !pane.isTitleUserEdited {
                    pane.title = sanitized
                }
            }
        }

        if let workingDirectory {
            updateDirectory(
                in: &pane, originalPane: originalPane, workingDirectory: workingDirectory,
                validatedLocalWorkingDirectory: validatedLocalWorkingDirectory
            )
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

    private static func updateRemoteHost(
        in pane: inout TerminalPane, title sanitized: String, localHostnames: Set<String>,
        validatedLocalWorkingDirectory: String?, localShellOwnsTerminal: () -> Bool
    ) {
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
                adoptRemoteHost(host, in: &pane)
            }
            if pane.remoteHost != nil {
                if pane.remoteConnectionHealth != .active {
                    pane.remoteForegroundLivenessSnapshot = nil
                }
                pane.remoteConnectionHealth = .active
            }
        }
    }

    private static func adoptRemoteHost(_ host: String, in pane: inout TerminalPane) {
        let originalPane = pane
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

    private static func updateDirectory(
        in pane: inout TerminalPane, originalPane: TerminalPane, workingDirectory: String,
        validatedLocalWorkingDirectory: String?
    ) {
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
}
