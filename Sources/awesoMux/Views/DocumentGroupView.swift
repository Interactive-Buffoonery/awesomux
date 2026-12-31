import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - DocumentGroupView

@MainActor
final class DocumentGroupScrollAnchorCapture {
    var tabID: DocumentPane.ID?
    var capture: (@MainActor () -> Int?)?
    var scroll: (@MainActor (Int) -> Bool)?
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

    var displayedDocument: DocumentPane? {
        isCompanion ? group.companionTab?.document : group.selectedTab
    }

    @State var mode: DocumentPaneMode = .document
    @State var fileBrowserFocusRequestID: UUID?
    @State var documentFocus = DocumentFocusHandoff()
    @FocusState var issueReaderFocused: Bool
    // INT-754: composer presentation is owned here, ABOVE DocumentPaneSendBar's
    // shell-activity-keyed `.id`, so a target-pane activity flip that rebuilds the
    // send bar can't tear the open composer down and lose the in-flight draft. The
    // context PINS the document + target pane resolved when the composer opened, so
    // a tab switch while it's open can't retarget the send or the focus restore.
    @State var composerContext: ComposerContext?
    @State var handoffStatus: String?
    @State var composerCopyDocumentID: DocumentPane.ID?
    @State var composerFocusPaneID: TerminalPane.ID?
    // INT-683: tracks the document's comment count across reloads to detect the
    // "all comments resolved" (> 0 -> 0) transition, and whether the resulting
    // inline notice is currently shown in the send bar.
    @State var commentResolution = CommentResolutionTracker()
    @State var showAllResolvedNotice = false
    // Pending settle window between a > 0 -> 0 candidate and its confirmation —
    // a non-atomic agent rewrite can read as a transient comment-free file, so
    // the drop must persist across this interval before the notice shows.
    @State var settleTask: Task<Void, Never>?
    // Per-tab render + scroll-position session-memory so a tab
    // switch neither flashes a spinner nor loses the reading position.
    @Environment(WorkspaceDocumentMemory.self) var workspaceDocumentMemory
    var tabMemory: DocumentTabMemory {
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
    var revisionMonitor: DocumentRevisionMonitor {
        DocumentRevisionMonitorRegistry.monitor(for: group.id)
    }
    @State var revisionInteractionActive = false
    // A representable updates this while SwiftUI is rendering, so keep the
    // callback in a stable reference rather than scheduling a `@State` write
    // that the update can discard.
    @State var scrollAnchorCapture = DocumentGroupScrollAnchorCapture()
    @State var pullRequestScrollCapture: (DocumentPane.ID, @MainActor () -> DocumentTabMemory.PullRequestScroll)?
    @State var annotationDraftCapture: (DocumentPane.ID, @MainActor () -> DocumentPaneView.AnnotationDraft?)?
    @State private var scrollCaptureID = UUID()
    // Live transcript refresh (#494). The gate outlives the `.task(id:)` it
    // serves, deliberately: an activation flip or a config-home change cancels
    // the loop while its detached render is still in flight, and the
    // replacement loop has to be able to supersede that render rather than let
    // it land on top of newer bytes. The pinned transcript is cached under the
    // same id so a flip costs a re-arm and one catch-up render instead of
    // another directory walk.
    @State var transcriptRenderGate = AgentTranscriptRenderGate()
    @State var pinnedTranscript: PinnedTranscript?

    @State var reviewAgentDraft: ReviewAgentDraftPresentation?
    @Environment(\.controlActiveState) var controlActiveState
    @Environment(DocumentComposeTabActionHandler.self) var documentTabActions
    @Environment(AppSettingsStore.self) var appSettingsStore

    static let resolveSettleInterval: Duration = .milliseconds(500)
    static let revisionExpandedDuration: Duration = .seconds(9)

    struct RevisionAutoCollapseTaskID: Equatable {
        let generation: Int?
        let canRun: Bool
    }

    struct TranscriptRefreshTaskID: Equatable {
        let identity: AgentTranscriptIdentity?
        /// The standardized path, not the URL. `config_home` is a mutable
        /// setting and the resolver has to agree with it, so leaving it out of
        /// the id would leave the loop watching the old root indefinitely.
        let configHome: String?
        let active: Bool
    }

    /// Drives the content-change handler: path for local remount agreement,
    /// remote identity so cache↔failure slot moves can suppress "Now showing".
    struct DocumentShownChangeKey: Equatable {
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
    struct PinnedTranscript {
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
            documentTabActions.scrollCaptures[scrollCaptureID] = .init(
                session: session.id, tab: document.id, capture: captureScrollPosition)
        }
        .onDisappear {
            documentTabActions.scrollCaptures[scrollCaptureID] = nil
        }
    }
}
