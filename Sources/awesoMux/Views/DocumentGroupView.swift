import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - DocumentGroupView

@MainActor
final class DocumentGroupScrollAnchorCapture {
    private var tabID: DocumentPane.ID?
    private var capture: (@MainActor () -> Int?)?
    private var scroll: (@MainActor (Int) -> Bool)?
    private var acceptsRegistrations = true

    func register(
        tabID: DocumentPane.ID,
        capture: @escaping @MainActor () -> Int?,
        scroll: @escaping @MainActor (Int) -> Bool
    ) {
        guard acceptsRegistrations else { return }
        self.tabID = tabID
        self.capture = capture
        self.scroll = scroll
    }

    func registeredCapture(for tabID: DocumentPane.ID) -> (@MainActor () -> Int?)? {
        guard self.tabID == tabID else { return nil }
        return capture
    }

    func registeredScroll(for tabID: DocumentPane.ID) -> (@MainActor (Int) -> Bool)? {
        guard self.tabID == tabID else { return nil }
        return scroll
    }

    func clear() {
        tabID = nil
        capture = nil
        scroll = nil
    }

    func stopAcceptingRegistrations() {
        acceptsRegistrations = false
        clear()
    }

    func resumeAcceptingRegistrations() {
        acceptsRegistrations = true
    }
}

@MainActor
enum DocumentGroupFragmentLanding {
    static func scrollToTop(
        tabID: DocumentPane.ID,
        access: DocumentGroupScrollAnchorCapture,
        storeAnchor: (Int) -> Void
    ) -> Bool {
        storeAnchor(0)
        guard let scroll = access.registeredScroll(for: tabID) else { return true }
        return scroll(0)
    }
}

/// The session's document viewer: `DocumentTabStripView` over the selected
/// tab's `DocumentPaneView` and send bar (or the inline file browser).
struct DocumentGroupView: View {
    let document: DocumentPane
    // Fully qualified: SwiftUI declares its own `DocumentGroup` scene type.
    let group: AwesoMuxCore.DocumentGroup
    let session: TerminalSession
    let sessionStore: SessionStore
    let runtime: GhosttyRuntime
    let terminalContent: AnyView?
    var isCompanion = false

    private var displayedDocument: DocumentPane? {
        isCompanion ? group.companionTab?.document : group.selectedTab
    }

    @State private var mode: DocumentPaneMode = .document
    @State private var fileBrowserFocusRequestID: UUID?
    @State private var documentFocus = DocumentFocusHandoff()
    @FocusState private var issueReaderFocused: Bool
    // INT-754: composer presentation is owned here, ABOVE DocumentPaneSendBar's
    // shell-activity-keyed `.id`, so a target-pane activity flip that rebuilds the
    // send bar can't tear the open composer down and lose the in-flight draft. The
    // context PINS the document + target pane resolved when the composer opened, so
    // a tab switch while it's open can't retarget the send or the focus restore.
    @State private var composerContext: ComposerContext?
    @State private var handoffStatus: String?
    @State private var composerCopyDocumentID: DocumentPane.ID?
    @State private var composerFocusPaneID: TerminalPane.ID?
    // INT-683: tracks the document's comment count across reloads to detect the
    // "all comments resolved" (> 0 -> 0) transition, and whether the resulting
    // inline notice is currently shown in the send bar.
    @State private var commentResolution = CommentResolutionTracker()
    @State private var showAllResolvedNotice = false
    // Pending settle window between a > 0 -> 0 candidate and its confirmation —
    // a non-atomic agent rewrite can read as a transient comment-free file, so
    // the drop must persist across this interval before the notice shows.
    @State private var settleTask: Task<Void, Never>?
    // Per-tab render + scroll-position session-memory so a tab
    // switch neither flashes a spinner nor loses the reading position.
    @Environment(WorkspaceDocumentMemory.self) private var workspaceDocumentMemory
    private var tabMemory: DocumentTabMemory {
        get { workspaceDocumentMemory.tabs }
        nonmutating set { workspaceDocumentMemory.tabs = newValue }
    }
    // Full revision details yield to a compact per-tab marker after a short
    // active-view dwell. The marker keeps the counts recoverable until the
    // user dismisses it, even when edits land while another app is active.
    // The monitor owns the indicator state plus the background-tab watchers
    // that populate it for unselected tabs (INT-782). It lives in the
    // group-keyed registry, not view @State, so a session switch does not
    // stop watching: edits made while this session is unmounted still record
    // and are revealed on return.
    // The strip and the tab beside it share one monitor, so change badges survive a move.
    private var revisionMonitor: DocumentRevisionMonitor {
        DocumentRevisionMonitorRegistry.monitor(for: group.id)
    }
    @State private var revisionInteractionActive = false
    // A representable updates this while SwiftUI is rendering, so keep the
    // callback in a stable reference rather than scheduling a `@State` write
    // that the update can discard.
    @State private var scrollAnchorCapture = DocumentGroupScrollAnchorCapture()
    @State private var pullRequestScrollCapture: (DocumentPane.ID, @MainActor () -> DocumentTabMemory.PullRequestScroll)?
    @State private var annotationDraftCapture: (DocumentPane.ID, @MainActor () -> DocumentPaneView.AnnotationDraft?)?
    @State private var scrollCaptureID = UUID()
    // Live transcript refresh (#494). The gate outlives the `.task(id:)` it
    // serves, deliberately: an activation flip or a config-home change cancels
    // the loop while its detached render is still in flight, and the
    // replacement loop has to be able to supersede that render rather than let
    // it land on top of newer bytes. The pinned transcript is cached under the
    // same id so a flip costs a re-arm and one catch-up render instead of
    // another directory walk.
    @State private var transcriptRenderGate = AgentTranscriptRenderGate()
    @State private var pinnedTranscript: PinnedTranscript?

    @State private var reviewAgentDraft: ReviewAgentDraftPresentation?
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(DocumentComposeTabActionHandler.self) private var documentTabActions
    @Environment(AppSettingsStore.self) private var appSettingsStore

    private static let resolveSettleInterval: Duration = .milliseconds(500)
    private static let revisionExpandedDuration: Duration = .seconds(9)

    private struct RevisionAutoCollapseTaskID: Equatable {
        let generation: Int?
        let canRun: Bool
    }

    private struct TranscriptRefreshTaskID: Equatable {
        let identity: AgentTranscriptIdentity?
        /// The standardized path, not the URL. `config_home` is a mutable
        /// setting and the resolver has to agree with it, so leaving it out of
        /// the id would leave the loop watching the old root indefinitely.
        let configHome: String?
        let active: Bool
    }

    /// Drives the content-change handler: path for local remount agreement,
    /// remote identity so cache↔failure slot moves can suppress "Now showing".
    private struct DocumentShownChangeKey: Equatable {
        let tabID: DocumentPane.ID
        let path: String
        let remoteIdentity: ResourceIdentity?

        init(_ document: DocumentPane) {
            tabID = document.id
            path = document.pullRequestIdentity?.webURL.absoluteString ?? document.fileURL.standardizedFileURL.path
            remoteIdentity = document.remoteResourceIdentity
        }
    }

    /// Keyed on what the pin is actually *of* — never on activation, which is
    /// part of the task id. Keying on the whole id would discard the pin on
    /// every window-activation flip and re-run full discovery, which is the one
    /// thing caching it is here to avoid.
    private struct PinnedTranscript {
        let identity: AgentTranscriptIdentity
        let configHome: String
        let transcript: AgentTranscript
    }

    var body: some View {
        VStack(spacing: 0) {
            // The strip's height includes the focus-accent reservation the
            // terminal panes render as a separate band (see
            // DocumentTabStripView.height), so no spacer is stacked here.
            DocumentTabStripView(
                group: group,
                session: session,
                isCompanion: isCompanion,
                isBrowsingFiles: terminalContent == nil && mode == .files,
                // Browsing ends in `replaceDocumentTab`, which refuses a tab
                // with durable provenance — offering it there is a dead end.
                canBrowseFiles: document.isEditable,
                filesToggleHelp: filesToggleHelp,
                selectedTaskProgress: selectedTaskProgress,
                revisionIndicators: revisionMonitor.indicators,
                onSelectTab: { tabID in
                    // Clicking the already-selected pill while the Files
                    // browser is open must still mean "show me this document" —
                    // the store treats same-tab selection as a no-op, so the
                    // cross-tab path's mode reset (the path onChange below)
                    // never fires for it.
                    if isCompanion || (tabID == group.selectedTabID && group.selectedTab != nil) {
                        setFilesVisible(false)
                        requestDocumentFocus(tabID)
                        return true
                    }
                    return documentTabActions.selectTab(tabID, in: session.id, store: sessionStore)
                },
                onCloseTab: { tab in
                    let closeTab = {
                        let closedTitle = tab.title
                        guard PullRequestDraftCloseGuard.closeTab(tab, in: session.id, store: sessionStore)
                        else { return }
                        SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore)
                        // Mirror the terminal close X's "Pane closed" announcement:
                        // the close either swaps a neighbor tab in (its own
                        // announcement follows via onChange) or collapses the
                        // viewer — both invisible to VoiceOver without this.
                        TerminalAccessibilityAnnouncer.announce(
                            String(
                                localized: "Closed \(closedTitle)",
                                comment: "VoiceOver announcement after closing a document tab"
                            )
                        )
                    }
                    if isCompanion || tab.id == group.selectedTabID {
                        documentTabActions.perform {
                            closeTab()
                            if sessionStore.session(id: session.id)?.layout.firstDocumentGroup?.tab(id: tab.id) == nil,
                                let anchor = group.companion?.anchorPaneID, isCompanion
                            {
                                PrimaryContentFocusRouter.requestTerminalFocus(
                                    sessionID: session.id, paneID: anchor, sessionStore: sessionStore
                                )
                            }
                        }
                    } else {
                        closeTab()
                    }
                },
                onExpandRevision: { tab in
                    if tab.id == displayedDocument?.id {
                        revisionMonitor.expand(for: tab)
                        revisionInteractionActive = false
                        setFilesVisible(false)
                    } else {
                        documentTabActions.perform {
                            revisionMonitor.expand(for: tab)
                            revisionInteractionActive = false
                            documentTabActions.selectTab(tab.id, in: session.id, store: sessionStore)
                        }
                    }
                },
                onDismissRevision: {
                    revisionMonitor.dismiss(for: document)
                    revisionInteractionActive = false
                },
                onRevisionInteractionChanged: { active in
                    revisionInteractionActive = active
                },
                onToggleFiles: {
                    guard document.isEditable else { return }
                    setFilesVisible(mode != .files)
                }
            )
            ZStack {
                documentContent
                    .opacity(terminalContent == nil ? 1 : 0)
                    .allowsHitTesting(terminalContent == nil)
                    .accessibilityHidden(terminalContent != nil)
                    .disabled(terminalContent != nil)
                terminalContent
            }
        }
        .onChange(of: isCompanion ? sessionStore.companionFocusRequest : nil) { _, request in
            guard request?.sessionID == session.id, request?.tabID == document.id else { return }
            requestDocumentFocus(document.id)
        }
        .onChange(of: documentTabActions.focusRequest) { _, _ in
            applyPendingFocusRequest()
        }
        .onChange(of: group.selectedTabID) { _, _ in
            applyPendingFocusRequest()
        }
        .onAppear(perform: applyPendingFocusRequest)
        .onChange(of: document.id, initial: true) { _, _ in
            documentTabActions.scrollCaptures[scrollCaptureID] = (session.id, document.id, captureScrollPosition)
        }
        .onDisappear {
            documentTabActions.scrollCaptures[scrollCaptureID] = nil
        }
    }
}

extension DocumentGroupView {

    @ViewBuilder
    private var documentContent: some View {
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

extension DocumentGroupView {

    private func captureScrollPosition() -> Bool {
        if let (tabID, capture) = pullRequestScrollCapture, tabID == document.id {
            tabMemory.storePullRequestScroll(capture(), for: document)
        }
        if let anchor = scrollAnchorCapture.registeredCapture(for: document.id)?() {
            tabMemory.storeScrollAnchor(anchor, for: document)
        }
        guard let (tabID, capture) = annotationDraftCapture, tabID == document.id,
            let draft = capture()
        else { return false }
        tabMemory.storeAnnotationDraft(draft, for: document)
        return true
    }

    private func syncRevisionMonitor(for group: AwesoMuxCore.DocumentGroup) {
        revisionMonitor.sync(
            tabs: group.tabs,
            selectedTabID: group.selectedTabID,
            companionTabID: group.companion?.tabID,
            cachedSource: { tabMemory.render(for: $0)?.renderedDoc?.source }
        )
    }

    private var revisionAutoCollapseTaskID: RevisionAutoCollapseTaskID {
        let indicator = revisionMonitor.indicator(for: document)
        return RevisionAutoCollapseTaskID(
            generation: indicator?.generation,
            canRun: indicator?.presentation == .expanded
                && mode == .document
                && terminalContent == nil
                && controlActiveState != .inactive
                && !revisionInteractionActive
        )
    }

    private func setFilesVisible(_ visible: Bool) {
        if !visible {
            fileBrowserFocusRequestID = nil
        }
        guard visible != (mode == .files) else { return }
        if visible {
            fileBrowserFocusRequestID = nil
            // Entering Files mode unmounts DocumentPaneView, killing the
            // capture closure's coordinator. Capture before changing mode.
            if let capture = scrollAnchorCapture.registeredCapture(for: document.id) {
                tabMemory.storeScrollAnchor(
                    capture(),
                    for: document
                )
            }
            scrollAnchorCapture.stopAcceptingRegistrations()
            revisionMonitor.collapse(for: document)
            revisionInteractionActive = false
        } else {
            scrollAnchorCapture.resumeAcceptingRegistrations()
        }
        mode = visible ? .files : .document
    }

    private func scrollFragmentTargetToTop(tabID: DocumentPane.ID) -> Bool {
        guard
            let currentGroup = sessionStore.session(id: session.id)?.layout.documentGroup(id: group.id),
            let target = currentGroup.tab(id: tabID)
        else { return false }
        return DocumentGroupFragmentLanding.scrollToTop(
            tabID: tabID,
            access: scrollAnchorCapture,
            storeAnchor: { anchor in
                tabMemory.storeScrollAnchor(anchor, for: target)
            }
        )
    }

    private func consumeFileBrowserRequest() {
        guard !isCompanion else { return }
        guard
            let request = documentTabActions.consumeFileBrowserRequest(
                in: session.id,
                groupID: group.id,
                documentID: document.id
            )
        else { return }
        guard
            group.selectedTabID == document.id
        else {
            return
        }
        setFilesVisible(true)
        fileBrowserFocusRequestID = request.id
    }

    private func requestDocumentFocus(_ tabID: DocumentPane.ID) {
        if displayedDocument?.id == tabID, displayedDocument?.issueIdentity != nil {
            issueReaderFocused = true
        } else {
            documentFocus.request(tabID)
        }
    }

    private func applyPendingFocusRequest() {
        guard
            let tabID = displayedDocument?.id,
            let currentGroup = sessionStore.session(id: session.id)?.layout.firstDocumentGroup,
            tabID == (isCompanion ? currentGroup.companion?.tabID : currentGroup.selectedTabID),
            let request = documentTabActions.consumeFocusRequest(in: session.id, tabID: tabID)
        else { return }
        setFilesVisible(false)
        if let intent = request.intent, intent.waitsForSheetDismissal {
            documentFocus.request(tabID, preserving: intent)
        } else {
            request.intent?.cancel()
            requestDocumentFocus(tabID)
        }
    }

    private var selectedTaskProgress: TaskProgress? {
        guard let progress = tabMemory.render(for: document)?.renderedDoc?.taskProgress,
            progress.total > 0
        else {
            return nil
        }
        return progress
    }

    private var filesToggleHelp: String {
        // Before the remote branch: browsing ends in `replaceDocumentTab`, which
        // is gated on `isEditable`, so on a transcript the toggle is a dead end
        // and has to say why rather than fall through to "Show Markdown files
        // in …" — or, worse, to the remote-snapshot sentence for a local file.
        if document.generatedDocumentKind == .agentTranscript {
            return String(
                localized: "Rendered agent transcripts can't browse to other files",
                comment: "Help text for the Files toggle when the visible document is a rendered agent transcript"
            )
        }
        if document.generatedDocumentKind == .branchChanges {
            return String(
                localized: "Rendered branch changes can't browse to other files",
                comment: "Help text for the Files toggle when the visible document is a rendered branch diff"
            )
        }
        if let origin = document.remoteSnapshotOrigin {
            return String(
                localized: "Remote snapshot from \(origin)",
                comment: "Help text for the Files toggle when the visible document is a read-only remote snapshot"
            )
        }
        if document.generatedDocumentKind != nil {
            return String(
                localized: "Generated documents can't browse to other files",
                comment: "Help text for the Files toggle when a generated document has unknown provenance"
            )
        }
        if mode == .files {
            return String(
                localized: "Back to \(document.title)",
                comment: "Help text for the Files toggle while the file browser is showing"
            )
        }
        guard
            let rootURL = DocumentFileBrowserView.rootURL(
                in: session,
                associatedWith: document.associatedTerminalPaneID
            )
        else {
            return String(
                localized: "Show Markdown files from this document's terminal folder",
                comment: "Help text for the Files toggle when no browse folder is known yet"
            )
        }
        return String(
            localized: "Show Markdown files in \(rootURL.path)",
            comment: "Help text for the Files toggle naming the folder it will browse"
        )
    }
}

extension DocumentGroupView {

    // MARK: - Composer

    private var annotationHandoffPresentation: AnnotationHandoffPresentation {
        switch resolveSendTarget(for: document.id) {
        case .available(let target):
            guard let provider = PlanAnnotationAuthor(agentKind: target.agentKind) else {
                // Annotation authorship requires a PlanAnnotationAuthor mapping;
                // providers outside the annotation protocol (Grok, shells)
                // present the generic disabled affordance instead of a "Send
                // to Grok" button that presentComposer would silently refuse.
                return Self.unmappedProviderHandoffPresentation
            }
            return AnnotationHandoffPresentation(
                title: target.agentKind == .codex
                    ? String(localized: "Copy for Codex", comment: "Annotation handoff action for Codex")
                    : String(
                        localized: "Send to \(provider.displayName)",
                        comment: "Annotation handoff button naming the verified target provider"
                    ),
                isEnabled: true,
                unavailableDescription: nil
            )
        case .unavailable(let reason):
            let isCodexCopy = session.layout.documentSendTarget(for: document.id)?.agentKind == .codex
            return AnnotationHandoffPresentation(
                title: isCodexCopy
                    ? String(localized: "Copy for Codex", comment: "Unavailable Codex annotation handoff action")
                    : String(
                        localized: "Send to Agent",
                        comment: "Disabled annotation handoff button when no verified provider is available"
                    ),
                isEnabled: false,
                unavailableDescription: DocumentPaneSendBar.unavailableDescription(for: reason, forCodexCopy: isCodexCopy)
            )
        }
    }

    /// Disabled handoff affordance for a target outside the annotation
    /// protocol, shaped like the generic unavailable presentation.
    static var unmappedProviderHandoffPresentation: AnnotationHandoffPresentation {
        AnnotationHandoffPresentation(
            title: String(
                localized: "Send to Agent",
                comment: "Disabled annotation handoff button when no verified provider is available"
            ),
            isEnabled: false,
            unavailableDescription: String(
                localized: "This agent doesn't support review annotations",
                comment: "Disabled annotation handoff reason when the document's agent has no annotation protocol mapping"
            )
        )
    }

    /// Opens the existing composer, pinning the document + resolved target it
    /// targets. An optional annotation id makes the popover action an explicit
    /// priority without adding another modal picker.
    private func presentComposer(
        selectedAnnotationID: String? = nil,
        openAnnotationIDs: [String]? = nil
    ) {
        guard document.isEditable, document.fileURL.isFileURL,
            case .available(let target) = resolveSendTarget(for: document.id),
            let provider = PlanAnnotationAuthor(agentKind: target.agentKind)
        else { return }
        let displayPath = NudgeComposer.absoluteLocalPath(for: document.fileURL) ?? document.fileURL.path
        let resolvedOpenAnnotationIDs =
            openAnnotationIDs
            ?? tabMemory.render(for: document)?.renderedDoc?.openAnnotationIDs
            ?? []
        handoffStatus = nil
        composerCopyDocumentID = target.agentKind == .codex ? document.id : nil
        composerFocusPaneID = target.agentKind == .codex ? nil : target.id
        composerContext = ComposerContext(
            documentID: document.id,
            fileURL: document.fileURL,
            targetPaneID: target.id,
            providerKind: target.agentKind,
            terminalTitle: target.title,
            workingDirectory: target.workingDirectory,
            title: target.agentKind == .codex
                ? String(localized: "Copy for Codex", comment: "Title of the Codex clipboard prompt composer")
                : String(
                    localized: "Send to \(target.agentKind.displayName)",
                    comment: "Title of the multiline provider handoff composer"
                ),
            seed: NudgeComposer.text(
                AnnotationHandoffInput(
                    provider: provider,
                    displayPath: displayPath,
                    selectedAnnotationID: selectedAnnotationID,
                    openAnnotationIDs: resolvedOpenAnnotationIDs
                )
            )
        )
    }

    /// Restores the document for Copy, or the pinned terminal for Send, when the composer
    /// closes (Cancel, Esc, close button, or a successful send) so keyboard/
    /// VoiceOver focus isn't stranded. Uses the captured pane id — which
    /// `focusSurface` safely no-ops for if it died — rather than re-running the
    /// eligibility probe, so an SSH/unverifiable target still restores focus.
    private func restoreFocusAfterComposer() {
        if let documentID = composerCopyDocumentID {
            composerCopyDocumentID = nil
            if displayedDocument?.id == documentID {
                documentFocus.request(documentID)
            }
            return
        }
        guard let paneID = composerFocusPaneID else { return }
        runtime.focusSurface(toPane: paneID)
        composerFocusPaneID = nil
    }

    /// Deterministic send target for a document — the same resolver the send bar
    /// uses, so nil associations recover to a direct sibling and stale explicit
    /// ones fail closed. Keyed by document id (not the current selection) so a
    /// pinned composer resolves against session.layout regardless of the tab shown.
    private func currentReviewAgent() -> ReviewAgentDestination? {
        guard sessionStore.selectedSessionID == session.id,
            let pane = sessionStore.session(id: session.id)?.activePane,
            pane.agentKindIsRuntimeEstablished,
            ExecutionContext(plan: pane.executionPlan).capability(.stageLocalDocumentPath).isAllowed,
            let foreground = runtime.foregroundComm(in: pane.id),
            AgentPromptGate.foregroundCommandMatches(pane.agentKind, observedCommand: foreground),
            let generation = runtime.foregroundGeneration(in: pane.id)
        else { return nil }
        let title = RichInputStaging.stagedPayload(pane.title)
        return ReviewAgentDestination(paneID: pane.id, generation: generation, label: "\(pane.agentKind.displayName) · \(title)")
    }

    private func resolveSendTarget(for documentID: DocumentPane.ID) -> DocumentNudgeTargetResolution {
        let integrations = appSettingsStore.agentIntegrations.value
        return DocumentPaneSendBar.resolveHandoffTarget(
            in: session.layout,
            for: documentID,
            isIntegrationEnabled: { kind in
                switch kind {
                case .claudeCode: integrations.claudeCode.enabled
                case .codex: integrations.codex.enabled
                case .openCode: integrations.openCode.enabled
                case .pi: integrations.pi.enabled
                case .grok: integrations.grok.enabled
                case .antigravity: integrations.antigravity.enabled
                case .shell, .hermes, .generic: false
                }
            },
            agentBinaryPath: { kind in
                switch kind {
                case .claudeCode: integrations.claudeCode.binaryPath
                case .codex: integrations.codex.binaryPath
                case .openCode: integrations.openCode.binaryPath
                case .pi: integrations.pi.binaryPath
                case .grok: integrations.grok.binaryPath
                case .antigravity: integrations.antigravity.binaryPath
                case .shell, .hermes, .generic: nil
                }
            },
            foregroundComm: { runtime.foregroundComm(in: $0) },
            foregroundGeneration: { runtime.foregroundGeneration(in: $0) },
            verifiedWaitingForegroundGeneration: { runtime.verifiedWaitingForegroundGeneration(in: $0) }
        )
    }

    /// Copies Codex drafts; stages other providers into the PINNED terminal.
    /// Codex availability authorizes clipboard delivery only. Re-resolves the
    /// pinned document at submit (the target may have died or its association
    /// changed while the composer was open) and refuses to send if the resolved
    /// target no longer matches — a tab switch can't retarget the paste. The
    /// payload is control-char sanitized before it reaches the live PTY. `.failed`
    /// keeps the composer open with the draft intact.
    private func stageComposerText(_ draft: String, in context: ComposerContext) -> RichInputSendResult {
        guard let currentDocument = session.layout.firstDocumentGroup?.tab(id: context.documentID),
            currentDocument.fileURL == context.fileURL,
            currentDocument.isEditable,
            currentDocument.fileURL.isFileURL
        else {
            let reason =
                context.providerKind == .codex
                ? String(
                    localized:
                        "Couldn't copy — the reviewed document changed or is no longer editable. Close this composer and reopen Copy for Codex.",
                    comment: "Copy refusal when the pinned document changed")
                : String(
                    localized:
                        "Couldn't send — the reviewed document changed or is no longer editable. Close this composer and reopen Send to Agent.",
                    comment: "Composer refusal when the captured local document identity changed"
                )
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        guard NudgeComposer.absoluteLocalPath(for: context.fileURL) != nil else {
            let reason =
                context.providerKind == .codex
                ? String(
                    localized:
                        "Couldn't copy — this file path contains control or direction-formatting characters. Your draft is preserved.",
                    comment: "Copy refusal when the exact document path is unsafe")
                : String(
                    localized:
                        "Couldn't send — this file path contains control or direction-formatting characters that cannot be pasted exactly. Your draft is preserved.",
                    comment: "Composer refusal when path sanitization would name a different file"
                )
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        return stageForCurrentTarget(draft, in: context)
    }

    private func stageForCurrentTarget(_ draft: String, in context: ComposerContext) -> RichInputSendResult {
        let resolution = resolveSendTarget(for: context.documentID)
        guard case .available(let target) = resolution, target.id == context.targetPaneID else {
            let reason: String
            if case .unavailable(let why) = resolution {
                reason = DocumentPaneSendBar.unavailableDescription(for: why, forCodexCopy: context.providerKind == .codex)
            } else {
                reason =
                    context.providerKind == .codex
                    ? String(
                        localized: "Couldn't copy — this document's terminal isn't available",
                        comment: "Copy refusal when the associated terminal is unavailable")
                    : String(
                        localized: "Couldn't send — this document's terminal isn't available",
                        comment: "Composer failure when a document has no eligible send target"
                    )
            }
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        guard target.agentKind == context.providerKind else {
            let reason =
                context.providerKind == .codex
                ? String(
                    localized: "Couldn't copy — this document's agent changed. Close this composer and reopen the handoff action.",
                    comment: "Copy refusal when the pinned provider changed")
                : String(
                    localized: "Couldn't send — the receiving terminal's agent changed. Close this composer and reopen Send to Agent.",
                    comment: "Composer refusal when the pinned pane now has a different provider"
                )
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        return deliverComposerText(draft, in: context)
    }

    private func deliverComposerText(_ draft: String, in context: ComposerContext) -> RichInputSendResult {
        let payload = RichInputStaging.stagedPayload(draft)
        guard !payload.isEmpty else {
            let reason =
                context.providerKind == .codex
                ? String(localized: "Nothing to copy", comment: "Copy refusal for an empty sanitized prompt")
                : String(
                    localized: "Nothing to send",
                    comment: "Composer failure when the draft is empty after sanitizing"
                )
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        if context.providerKind == .codex {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(payload, forType: .string) else {
                let reason = String(
                    localized: "Couldn't copy — your draft is preserved. Try again.",
                    comment: "Clipboard handoff failure with the composer still open")
                TerminalAccessibilityAnnouncer.announce(reason)
                return .failed(reason)
            }
            let message = String(
                localized: "Copied for Codex — paste when ready", comment: "Visible and spoken confirmation after copying a document prompt"
            )
            handoffStatus = message
            TerminalAccessibilityAnnouncer.announce(message)
            return .sent
        }
        if runtime.sendText(payload, toPane: context.targetPaneID) {
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Pasted into this document's terminal — press Return there to send",
                    comment: "VoiceOver announcement after staging composed text into the associated terminal prompt"
                )
            )
            return .sent
        }
        let reason = String(
            localized: "Couldn't send — this document's terminal isn't running",
            comment: "Composer failure when the target terminal's process has exited"
        )
        TerminalAccessibilityAnnouncer.announce(reason)
        return .failed(reason)
    }
}

private struct ReviewAgentDraftPresentation: Identifiable {
    let id = UUID()
    let source: PullRequestAgentDraftSource
    let destination: ReviewAgentDestination?
}

private struct ReviewAgentDestination: Equatable {
    let paneID: TerminalPane.ID
    let generation: AgentForegroundIncarnation
    let label: String
}

/// Pins the document + resolved target a composer targets, captured when it
/// opens so a later tab switch can't retarget the send or focus restore.
private struct ComposerContext: Identifiable {
    let id = UUID()
    let documentID: DocumentPane.ID
    let fileURL: URL
    let targetPaneID: TerminalPane.ID
    let providerKind: AgentKind
    let terminalTitle: String
    let workingDirectory: String
    let title: String
    let seed: String
}

struct DocumentNudgeSendBarID: Hashable {
    let documentID: DocumentPane.ID
    let shellActivity: ShellActivity?
    let agentKind: AgentKind?
    let agentState: AgentState?

    init(documentID: DocumentPane.ID, target: TerminalPane?) {
        self.documentID = documentID
        shellActivity = target?.shellActivity
        agentKind = target?.agentKind
        agentState = target?.agentState
    }
}

private enum DocumentPaneMode {
    case document
    case files
}
