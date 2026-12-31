import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension DocumentGroupView {

    @ViewBuilder var markdownContent: some View {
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
                        try? await ContinuousClock().sleep(for: Self.resolveSettleInterval)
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
                isVisible: terminalContent == nil && controlActiveState != .inactive && sessionStore.selectedSessionID == session.id,
                legacy: {
                    markdown
                    sendBar
                }
            )
            .id(document.id)
        } else {
            markdown
            sendBar
        }
    }
}
