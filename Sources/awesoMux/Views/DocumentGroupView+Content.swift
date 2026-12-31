import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension DocumentGroupView {

    @ViewBuilder
    var documentContent: some View {
        VStack(spacing: 0) {
            switch (document.generatedDocumentKind, mode) {
            case (.githubIssue, _):
                if let identity = document.issueIdentity {
                    IssuePaneView(
                        model: workspaceDocumentMemory.issue(for: document, identity: identity),
                        savedPosition: document.issueViewPosition ?? .init(),
                        readerFocus: $issueReaderFocused,
                        openedByUser: document.pullRequestOpenRequestID != nil,
                        isVisible: terminalContent == nil && controlActiveState != .inactive
                            && sessionStore.selectedSessionID == session.id,
                        savePosition: { sessionStore.updateIssuePane(document, in: session.id, viewPosition: $0) },
                        onPullRequest: { sessionStore.updateIssuePane(document, in: session.id, pullRequest: $0) }
                    )
                    .id(identity)
                }
            case (.pullRequest, _) where document.pullRequestIdentity != nil:
                PullRequestPaneView(
                    document: document,
                    isVisible: terminalContent == nil && controlActiveState != .inactive && sessionStore.selectedSessionID == session.id,
                    refreshRequest: document.pullRequestOpenRequestID,
                    onViewStateChange: { state in
                        sessionStore.updatePullRequestPane(document.id, in: session.id, viewState: state)
                    },
                    openSourceControlSettings: {
                        NotificationCenter.default.post(name: .openSourceControlSettings, object: nil)
                    },
                    onRefreshRequestConsumed: { request in
                        sessionStore.updatePullRequestPane(document.id, in: session.id, consumedOpenRequestID: request)
                    },
                    onFocusableView: { documentFocus.register($0, for: document.id) },
                    onDocumentUnavailable: { documentFocus.cancel() },
                    terminalSessionID: session.id,
                    localWorkspace: session,
                    initialScroll: tabMemory.pullRequestScroll(for: document),
                    onRegisterScrollCapture: { pullRequestScrollCapture = (document.id, $0) }
                )
                .environment(
                    \.pullRequestAgentHandoff,
                    PullRequestAgentHandoff { source in
                        guard source.identity == document.pullRequestIdentity, source.hasCurrentProfile else { return }
                        reviewAgentDraft = ReviewAgentDraftPresentation(source: source, destination: currentReviewAgent())
                    }
                )
                .id(document.id)
            case (_, .document):
                let markdown = DocumentPaneView(
                    pane: document,
                    onTextViewAvailable: { documentFocus.register($0, for: document.id) },
                    onDocumentUnavailable: { documentFocus.cancel() },
                    cachedRender: tabMemory.render(for: document),
                    initialScrollAnchor: tabMemory.scrollAnchor(for: document),
                    initialCopyMode: tabMemory.isCopyMode(for: document),
                    onCopyModeChanged: { isCopyMode in
                        tabMemory.storeCopyMode(isCopyMode, for: document)
                    },
                    onCommentCountChanged: { count in
                        if commentResolution.observe(commentCount: count) {
                            // Candidate resolve: wait out the settle window so a
                            // transient zero from a non-atomic rewrite can't
                            // flash the notice. confirmResolve() double-checks
                            // the drop is still standing when the timer fires.
                            settleTask?.cancel()
                            let fileName = document.fileURL.lastPathComponent
                            settleTask = Task { @MainActor in
                                try? await Task.sleep(for: Self.resolveSettleInterval)
                                guard !Task.isCancelled else { return }
                                if commentResolution.confirmResolve() {
                                    showAllResolvedNotice = true
                                    // The inline notice is invisible to screen
                                    // readers (WCAG 4.1.3); name the file so users
                                    // with several documents open know which one.
                                    TerminalAccessibilityAnnouncer.announce(
                                        String(
                                            localized: "\(fileName): all comments resolved",
                                            comment: "VoiceOver announcement when a document's last review comment is resolved"
                                        )
                                    )
                                }
                            }
                        } else if count > 0 {
                            // Comments came back (a new one was added after a
                            // resolve) — retract a stale notice immediately and
                            // cancel any settle window in flight.
                            settleTask?.cancel()
                            showAllResolvedNotice = false
                        }
                    },
                    onRenderCompleted: { render in
                        tabMemory.storeRender(
                            render, for: document,
                            mountedTabIDs: Set(workspaceDocumentMemory.mountedTabIDs.values))
                        // What just rendered is now what the user has seen:
                        // the monitor's background diffs for this tab measure
                        // from here on.
                        revisionMonitor.noteRenderCompleted(
                            source: render.renderedDoc?.source,
                            for: document
                        )
                    },
                    // A link inside a document inherits the CURRENT tab's
                    // terminal, not the active pane's.
                    onOpenDocumentLink: { url in
                        // Preserve the source tab's association only when it is
                        // still live. A stale id must not poison an existing
                        // nil-associated tab during same-file dedup, and nil stays
                        // nil so Send to Agent can use its deterministic recovery path.
                        let liveAssociation = document.associatedTerminalPaneID.flatMap {
                            session.layout.pane(id: $0)?.id
                        }
                        if let sourceIdentity = document.remoteResourceIdentity {
                            Task { @MainActor in
                                if let openedID = await RemoteMarkdownDocumentLinkNavigation.open(
                                    url: url,
                                    from: sourceIdentity,
                                    sourceDocumentID: document.id,
                                    in: session.id,
                                    associatedWith: liveAssociation,
                                    sessionStore: sessionStore,
                                    onScrollFragmentTargetToTop: { tabID in
                                        scrollFragmentTargetToTop(tabID: tabID)
                                    }
                                ) {
                                    documentTabActions.requestFocus(for: openedID, in: session.id)
                                }
                            }
                            return
                        }
                        guard document.isEditable else { return }
                        // Re-assert the router's contract at the sink: the old
                        // GhosttyRuntime.openURL path re-ran this exact check,
                        // and a future caller that skips the router shouldn't
                        // get a free pass into the tab model.
                        guard let documentURL = MarkdownLinkIntercept.documentURL(forFileURL: url) else { return }
                        if let openedID = sessionStore.openDocumentPane(
                            fileURL: documentURL,
                            in: session.id,
                            associatedWith: liveAssociation,
                            associationPolicy: .preserveNil
                        ) {
                            documentTabActions.requestFocus(for: openedID, in: session.id)
                        }
                    },
                    // A VoiceOver user who isn't parked on the tab strip never
                    // encounters the pill, so recordSelected announces the
                    // appearance — same reasoning as the send bar's
                    // nudge-failure and the all-resolved notice.
                    onRevision: { diff in
                        revisionMonitor.recordSelected(diff, for: document)
                    },
                    // Lazy: the projection issues a live foreground probe, so
                    // it is evaluated only when a comment popover is about to
                    // open — not on every body recomputation (one live probe
                    // per user action, matching the send bar's resolution).
                    annotationHandoffProvider: { annotationHandoffPresentation },
                    onSendAnnotation: { annotationID, openAnnotationIDs in
                        presentComposer(
                            selectedAnnotationID: annotationID,
                            openAnnotationIDs: openAnnotationIDs
                        )
                    },
                    onRegisterScrollAnchorCapture: { capture, scroll in
                        scrollAnchorCapture.register(
                            tabID: document.id,
                            capture: capture,
                            scroll: scroll
                        )
                    },
                    onRegisterAnnotationDraftCapture: { annotationDraftCapture = (document.id, $0) },
                    takeAnnotationDraft: { tabMemory.takeAnnotationDraft(for: document) },
                    collapsedSections: tabMemory.collapsedSections(for: document),
                    onSectionToggled: { key in tabMemory.toggleSection(key, for: document) }
                )
                .id(DocumentPaneContentIdentity.remountID(for: document))
                .overlay {
                    RemoteMarkdownFetchProgressOverlayHost(
                        sessionID: session.id,
                        identity: document.remoteResourceIdentity
                    )
                }
                let sendBar = DocumentPaneSendBar(
                    pane: document,
                    session: session,
                    runtime: runtime,
                    showAllResolvedNotice: $showAllResolvedNotice,
                    onCompose: { presentComposer() },
                    handoffStatus: handoffStatus,
                    sectionKeys: tabMemory.sectionIndex(for: document)?.keys ?? [],
                    collapsedSections: tabMemory.collapsedSections(for: document),
                    onSetCollapsedSections: { tabMemory.setCollapsedSections($0, for: document) }
                )
                // Fresh identity per tab so a failure state (Peach button) from
                // one tab never bleeds into the next tab's healthy send bar. A
                // shell-activity flip is the existing event-driven invalidation
                // for command submit/finish, so leaving manual SSH also forces a
                // fresh foreground check without polling. Agent kind/state
                // flips invalidate the same way so the prompt gate's label and
                // enabled state track the target's hook-driven transitions
                // (running -> waiting) without polling (INT-569).
                .id(
                    DocumentNudgeSendBarID(
                        documentID: document.id,
                        target: session.layout.documentSendTarget(for: document.id)
                    )
                )

                if document.generatedDocumentKind == .branchChanges {
                    LocalBranchChangesView(
                        pane: document,
                        session: session,
                        onFocusableView: { documentFocus.register($0, for: document.id) },
                        isVisible: terminalContent == nil && controlActiveState != .inactive && sessionStore.selectedSessionID == session.id
                    ) {
                        markdown
                        sendBar
                    }
                    .id(document.id)
                } else {
                    markdown
                    sendBar
                }
            case (_, .files):
                DocumentFileBrowserView(
                    rootURL: DocumentFileBrowserView.rootURL(
                        in: session,
                        associatedWith: document.associatedTerminalPaneID
                    ),
                    currentFileURL: document.fileURL,
                    onOpen: { fileURL in
                        if sessionStore.replaceDocumentPane(
                            documentID: document.id,
                            fileURL: fileURL,
                            in: session.id
                        ) {
                            setFilesVisible(false)
                            documentFocus.request(document.id)
                        }
                    },
                    onCancel: {
                        setFilesVisible(false)
                    },
                    focusRequestID: fileBrowserFocusRequestID
                )
            }
        }
        .sheet(item: $reviewAgentDraft) { presentation in
            PullRequestAgentDraftSheet(
                source: presentation.source,
                destination: presentation.destination?.label,
                destinationIsCurrent: { currentReviewAgent() == presentation.destination }
            )
        }
        .sheet(item: $composerContext, onDismiss: restoreFocusAfterComposer) { context in
            RichInputComposerSheet(
                seed: context.seed,
                title: context.title,
                reviewedFilePath: context.fileURL.path,
                receivingTerminal: context.terminalTitle,
                capturedWorkingDirectory: context.workingDirectory,
                isCopy: context.providerKind == .codex,
                onSend: { stageComposerText($0, in: context) },
                onClose: { composerContext = nil }
            )
        }
        .onChange(of: document.fileURL) { handoffStatus = nil }
        .onChange(of: document.id, initial: true) { _, id in
            workspaceDocumentMemory.mountedTabIDs[isCompanion] = id
        }
        // One handler for both selection changes and tab-set changes so the
        // capture-then-prune order is deterministic (two separate onChange
        // modifiers give no ordering guarantee, and pruning before capturing
        // would resurrect a just-closed tab's memory entry).
        .onChange(of: group) { oldGroup, newGroup in
            if isCompanion {
                syncRevisionMonitor(for: newGroup)
                return
            }
            let followChrome =
                issueReaderFocused
                || DocumentFocusHandoff.isDocumentChrome(
                    NSApp.keyWindow?.firstResponder)
            let hasSheetFocusIntent = documentTabActions.selectionHasSheetFocusIntent(
                for: newGroup.selectedTabID, in: session.id
            )
            if oldGroup.selectedTabID != newGroup.selectedTabID {
                if newGroup.selectedTerminal != nil { setFilesVisible(false) }
                handoffStatus = nil
                documentFocus.selectedTabDidChange(to: newGroup.selectedTabID)
            }
            if oldGroup.selectedTabID != newGroup.selectedTabID,
                let oldSelectedTabID = oldGroup.selectedTabID
            {
                documentTabActions.clearFileBrowserRequest(
                    in: session.id,
                    groupID: oldGroup.id,
                    documentID: oldSelectedTabID
                )
            }
            if oldGroup.selectedTabID != newGroup.selectedTabID,
                let oldSelectedTabID = oldGroup.selectedTabID,
                let outgoingTab = oldGroup.tab(id: oldSelectedTabID)
            {
                // Snapshot the outgoing tab's reading position while its text
                // view is still mounted (onChange runs before the remount
                // commits). If the registration has already moved to the
                // incoming tab, the tag mismatch skips the capture — losing one
                // anchor beats saving the wrong tab's position.
                if let capture = scrollAnchorCapture.registeredCapture(for: oldSelectedTabID) {
                    tabMemory.storeScrollAnchor(capture(), for: outgoingTab)
                }
                if newGroup.companion?.tabID != oldSelectedTabID {
                    tabMemory.clearPullRequestScroll(for: outgoingTab)
                }
            }
            if oldGroup.selectedTabID != newGroup.selectedTabID,
                let oldSelectedTabID = oldGroup.selectedTabID,
                let outgoingTab = oldGroup.tab(id: oldSelectedTabID)
            {
                revisionMonitor.collapse(for: outgoingTab)
                // A document kept alive behind a terminal tab does not render
                // again on return, so what was on screen becomes the baseline now.
                revisionMonitor.noteRenderCompleted(
                    source: tabMemory.render(for: outgoingTab)?.renderedDoc?.source,
                    for: outgoingTab
                )
                revisionInteractionActive = false
            }
            tabMemory.prune(keeping: newGroup.tabs)
            workspaceDocumentMemory.pruneIssues(keeping: newGroup.tabs)
            syncRevisionMonitor(for: newGroup)
            if oldGroup.selectedTabID != newGroup.selectedTabID,
                let newSelectedTabID = newGroup.selectedTabID,
                let incomingTab = newGroup.tab(id: newSelectedTabID)
            {
                // Catch an edit that fell into a watcher debounce window
                // during the selection change, before the remount silently
                // adopts the on-disk content (INT-782).
                revisionMonitor.reconcile(tab: incomingTab)
            }
            if oldGroup.companion?.tabID == newGroup.companion?.tabID, followChrome, !hasSheetFocusIntent, newGroup.selectedTab != nil,
                let incomingID = newGroup.selectedTabID,
                oldGroup.selectedTabID != newGroup.selectedTabID
                    || oldGroup.selectedTab?.fileURL.standardizedFileURL.path
                        != newGroup.selectedTab?.fileURL.standardizedFileURL.path
            {
                requestDocumentFocus(incomingID)
            }
        }
        // Same key as DocumentPaneView's remount `.id` above so the tracker
        // reset and the child remount agree on what counts as different content.
        .onChange(of: DocumentShownChangeKey(document)) { oldKey, newKey in
            guard oldKey != newKey else { return }
            // Switching the pane to different content starts a fresh tracker:
            // the new file's first count is an initial load, not a resolve of
            // the old file's comments. Also drop any notice left over from the
            // old file. Remote cache↔failure slot moves still change `path`
            // and need this reset even though they do not remount.
            settleTask?.cancel()
            commentResolution = CommentResolutionTracker()
            showAllResolvedNotice = false
            syncRevisionMonitor(for: group)
            revisionInteractionActive = false
            // A tab switch always lands on the new tab's document. Without this
            // reset, a Files browser opened on tab A survives an async
            // selection change (agent hook, dedup select) and its next commit
            // replaces whichever tab won selection in the meantime (INT-748).
            setFilesVisible(false)
        }
        // Nil while a terminal tab covers the document, so changes behind it stay
        // silent and returning to the same document is still announced.
        .onChange(of: terminalContent == nil ? DocumentShownChangeKey(document) : nil) { oldKey, newKey in
            guard let newKey else { return }
            // The single announcement for EVERY selection path — strip click,
            // keyboard next/previous-tab, dedup open, agent hook. The strip's
            // pills don't announce on their own, so this doesn't double-speak.
            // Suppressed when a remote tab only moved between cache and failure
            // slots: that is a refresh, and `RemoteMarkdownTabRefresh` speaks
            // the fetch outcome instead.
            if DocumentShownAnnouncementPolicy.shouldAnnounceNowShowing(
                previousRemoteIdentity: oldKey?.remoteIdentity,
                currentRemoteIdentity: newKey.remoteIdentity
            ) {
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Now showing \(document.title)",
                        comment: "VoiceOver announcement when the visible document tab changes"
                    )
                )
            }
        }
        .onAppear(perform: consumeFileBrowserRequest)
        .onChange(of: documentTabActions.fileBrowserRequest?.id) { _, _ in
            consumeFileBrowserRequest()
        }
        // The settle task is cancelled on tab switch by the onChange above, but
        // the viewer itself can unmount (last tab closed, session closed) with
        // the 500 ms window still pending — and its announcement is a side
        // effect VoiceOver would speak for a document that no longer exists.
        .onDisappear {
            documentFocus.cancel()
            settleTask?.cancel()
            documentTabActions.clearFileBrowserRequest(
                in: session.id,
                groupID: group.id,
                documentID: document.id
            )
            // Watchers deliberately keep running across a session switch. The
            // sweep only releases monitors whose group left every layout —
            // this disappearance may BE that close, and the store mutation
            // has already landed by the time onDisappear runs.
            DocumentRevisionMonitorRegistry.prune(keeping: liveDocumentGroupIDs)
        }
        // Initial sync must not wait for a group mutation: a restored
        // multi-tab group needs its background watchers immediately. The
        // reconcile covers the selected tab, which neither pipeline watched
        // while this session was unmounted (no pane, and the monitor skips
        // the selected tab).
        .task {
            DocumentRevisionMonitorRegistry.prune(keeping: liveDocumentGroupIDs)
            syncRevisionMonitor(for: group)
            revisionMonitor.reconcileAll()
        }
        .task(id: revisionAutoCollapseTaskID) {
            guard revisionAutoCollapseTaskID.canRun,
                let indicator = revisionMonitor.indicator(for: document)
            else {
                return
            }
            let generation = indicator.generation
            let clock = ContinuousClock()
            let startedAt = clock.now
            let remaining =
                revisionMonitor.remainingExpandedTime(
                    of: Self.revisionExpandedDuration,
                    for: document
                ) ?? Self.revisionExpandedDuration
            if remaining > .zero {
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    revisionMonitor.recordActiveViewingTime(
                        clock.now - startedAt,
                        for: document,
                        generation: generation
                    )
                    return
                }
            }
            revisionMonitor.recordActiveViewingTime(
                clock.now - startedAt,
                for: document,
                generation: generation
            )
            guard revisionAutoCollapseTaskID.canRun,
                let current = revisionMonitor.indicator(for: document),
                current.generation == generation,
                current.presentation == .expanded
            else {
                return
            }
            revisionMonitor.collapse(for: document)
        }
        // Only the selected tab of a group is ever mounted as a
        // `DocumentGroupView` (see `TerminalPaneView`), so an unselected
        // transcript tab never refreshes — structurally, not by a check here.
        .task(id: transcriptRefreshTaskID) {
            let taskID = transcriptRefreshTaskID
            guard let identity = taskID.identity, let configHome = taskID.configHome else {
                // A pin holds an open descriptor on the provider's log. A tab
                // that is no longer a transcript must not keep one alive for
                // the life of the group view.
                pinnedTranscript = nil
                return
            }
            if pinnedTranscript?.identity != identity || pinnedTranscript?.configHome != configHome {
                pinnedTranscript = nil
            }
            guard taskID.active else { return }
            await AgentTranscriptLiveRefresh(
                identity: identity,
                configHome: URL(fileURLWithPath: configHome, isDirectory: true),
                gate: transcriptRenderGate,
                pinned: pinnedTranscript?.transcript,
                onPin: {
                    pinnedTranscript = PinnedTranscript(
                        identity: identity,
                        configHome: configHome,
                        transcript: $0
                    )
                }
            ).run()
        }
    }

    /// Nil `identity` for every non-transcript tab, which is what makes the
    /// task above a no-op for them. OpenCode is also nil here: its transcript
    /// comes from SQLite, while `AgentTranscriptLiveRefresh` follows one JSONL
    /// file and cannot safely refresh a database snapshot.
    private var transcriptRefreshTaskID: TranscriptRefreshTaskID {
        let identity = document.agentTranscriptIdentity.flatMap { identity in
            AgentTranscriptLiveRefresh.supports(agentKind: identity.agentKind)
                ? identity
                : nil
        }
        let configHome = identity.flatMap { identity in
            AgentConfigHome.url(
                for: identity.agentKind,
                setup: AgentConfigHome.setup(
                    for: identity.agentKind,
                    in: appSettingsStore.agentIntegrations.value
                )
            )
        }
        return TranscriptRefreshTaskID(
            identity: identity,
            configHome: configHome?.standardizedFileURL.path,
            // Without this gate a 20-minute background agent run re-renders for
            // its whole duration behind an inactive window.
            active: terminalContent == nil && controlActiveState != .inactive
        )
    }

    private var liveDocumentGroupIDs: Set<AwesoMuxCore.DocumentGroup.ID> {
        DocumentRevisionMonitorRegistry.liveGroupIDs(in: sessionStore)
    }
}
