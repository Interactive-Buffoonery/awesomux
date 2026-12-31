import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

extension DocumentPaneView {

    // MARK: - Sub-views

    @ViewBuilder
    func loadedView(
        snapshot: MarkdownDocumentSnapshot?
    ) -> some View {
        let snapshot = Self.editableSnapshot(snapshot, isBannerShowing: showsOversizeBanner)
        if let doc = renderedDoc {

            let content = presentation(for: doc, snapshot: snapshot)
            documentContent(content)
                .sheet(
                    isPresented: documentNotePresented, onDismiss: restoreDocumentFocus,
                    content: {
                        documentNoteEditor(allowsEditing: !content.isReadOnly && snapshot != nil)
                    })
        } else {
            // Unreachable: `.loaded` always arrives with a rendered document.
            // `loadAndRender` returns a nil document only for non-`.loaded`
            // results, `DocumentTabMemory.Render.init` traps on the pairing,
            // and the two are assigned together. Kept as a spinner rather than
            // a second renderer so this branch cannot rot into a divergent
            // rendering path — it has no content to show that the real one
            // would not show better.
            ProgressView()
                .accessibilityLabel("Loading document")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private struct DocumentPresentation {
        let doc: RenderedDocument
        let snapshot: MarkdownDocumentSnapshot?
        let isReadOnly: Bool
        let annotationProjection: DocumentAnnotationProjection
        let copyModeAvailable: Bool
        let copyModeActive: Bool
        let annotationsInteractive: Bool
        let spanTouchesMark: Bool
        let hiddenIDs: Set<String>
    }
    private func presentation(for doc: RenderedDocument, snapshot: MarkdownDocumentSnapshot?) -> DocumentPresentation {
        let isReadOnly = !pane.isEditable
        let annotationProjection = DocumentAnnotationProjection(document: doc)
        let copyModeAvailable =
            pane.isEditable && DocumentCopyModePolicy.isAvailable(in: annotationProjection)
        let copyModeActive =
            pane.isEditable
            && DocumentCopyModePolicy.isActive(
                requested: isCopyMode,
                projection: annotationProjection
            )
        let annotationsInteractive = snapshot != nil && !copyModeActive
        let spanTouchesMark =
            selectedSourceSpan.map {
                SelectionSourceMapping.spanTouchesExistingMark($0, in: doc)
            } ?? false
        // Hoisted: body re-evaluates per selection event, and these build
        // fresh collections.
        let hiddenIDs = DocumentCopyModePolicy.hiddenAnnotationIDs(
            in: annotationProjection,
            copyModeAvailable: copyModeAvailable,
            isCopyMode: copyModeActive,
            hideResolved: hideResolved
        )

        return DocumentPresentation(
            doc: doc, snapshot: snapshot, isReadOnly: isReadOnly, annotationProjection: annotationProjection,
            copyModeAvailable: copyModeAvailable, copyModeActive: copyModeActive, annotationsInteractive: annotationsInteractive,
            spanTouchesMark: spanTouchesMark, hiddenIDs: hiddenIDs)
    }
    private func documentContent(_ content: DocumentPresentation) -> some View {
        let doc = content.doc
        let snapshot = content.snapshot
        let isReadOnly = content.isReadOnly
        let annotationProjection = content.annotationProjection
        return ZStack {
            VStack(spacing: 0) {
                // Local first when somehow both apply: it is the one with
                // an editing consequence to announce.
                if showsOversizeBanner {
                    DocumentOversizeBanner(fileName: pane.title)
                } else if let remoteStaleBannerKind {
                    DocumentOversizeBanner(fileName: pane.title, kind: remoteStaleBannerKind)
                }
                // Editable documents always expose the single document-note
                // action; snapshots show it only when a note exists.
                if !isReadOnly || annotationProjection.documentNote != nil || !doc.annotations.isEmpty {
                    documentAnnotationBar(
                        doc: doc,
                        annotationProjection: annotationProjection,
                        snapshot: snapshot
                    )
                }
                DocumentFindBar(
                    search: documentSearch,
                    isTranscript: pane.generatedDocumentKind == .agentTranscript || pane.agentTranscriptIdentity != nil
                )
                // Empty documents still mount the text view so tab-selection
                // handoff has a key-view target. The overlay is visual only.
                ZStack {

                    markdownView(content)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(terminalBackgroundColor)
                        .contextMenu {

                            documentActions(content)
                        }
                    if doc.runs.isEmpty {
                        Text("This document is empty.")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }

    }
    private func markdownView(_ content: DocumentPresentation) -> some View {
        let doc = content.doc
        let snapshot = content.snapshot
        return MarkdownTextView(
            doc: doc,
            selectedSourceSpan: $selectedSourceSpan,
            highlightColor: highlightColor,
            textColor: markdownTextColor,
            terminalBackground: NSColor(terminalBackgroundColor),
            // Editable local documents resolve relative links against the
            // on-disk directory. Remote snapshots resolve against the
            // remote document directory via `remoteDocumentLinkIdentity`
            // — never the local cache folder.
            relativeLinkBaseURL: pane.remoteResourceIdentity == nil
                ? pane.fileURL.deletingLastPathComponent()
                : nil,
            remoteDocumentLinkIdentity: pane.remoteResourceIdentity,
            // Remote Md→Md navigation is allowed; generated read-only
            // documents (transcripts, diffs) stay plain-text for .md links.
            allowsDocumentLinks: pane.isEditable || pane.remoteResourceIdentity != nil,
            annotationsInteractive: content.annotationsInteractive,
            copiesPlainTextOnly: content.copyModeActive,
            onPillClicked: { markID, pillRect, anchorView in
                guard let snapshot else { return }
                showCommentPopover(
                    markID: markID,
                    pillRect: pillRect,
                    anchorView: anchorView,
                    doc: doc,
                    snapshot: snapshot
                )
            },

            onAddPillClicked: { rect, anchor in composeSelection(content, rect: rect, anchor: anchor) },
            selectionTouchesMark: content.spanTouchesMark || content.isReadOnly || !content.annotationsInteractive,
            onTextViewAvailable: attachTextView,
            textAccessibilityLabel: doc.runs.isEmpty
                ? String(localized: "\(pane.title) is empty")
                : String(
                    localized: "\(pane.title), document content",
                    comment:
                        "Accessibility label for a document text view with content; the placeholder is the file name"),
            // Auto-present compose popover when the user
            // finalizes a selection (mouseUp with a non-empty, non-mark-touching
            // span). Guard: don't re-present if a popover is already open (covers
            // the "select-to-copy" case where user cancelled then re-selects —
            // the popover already closed on Cancel/Esc/click-away, so re-selection
            // correctly re-opens the composer with a clean state).
            onSelectionFinalized: { span, trailingRect, nativeTextView in

                finalizeSelection(content, span: span, rect: trailingRect, anchor: nativeTextView)
            },
            onSelectionChanged: selectionChanged,
            protectsSelectionDuringSourceUpdates: pane.agentTranscriptIdentity != nil,

            onSourceUpdateDeferred: deferSourceUpdate,
            scrollAnchorOffset: pendingScrollAnchor,

            onRegisterScrollAnchorCapture: registerScrollAnchor,
            onOpenDocumentLink: onOpenDocumentLink,
            hiddenAnnotationIDs: content.hiddenIDs,
            sectionIndex: localSectionIndex,
            collapsedSections: collapsedSections,
            onSectionToggled: onSectionToggled,
            documentSearch: documentSearch
        )

    }
    private func composeSelection(_ content: DocumentPresentation, rect pillRect: NSRect, anchor anchorView: NSView) {
        let snapshot = content.snapshot
        let doc = content.doc
        guard !content.isReadOnly, let snapshot,
            let span = selectedSourceSpan, !content.spanTouchesMark
        else { return }
        showComposePopover(
            span: span,
            pillRect: pillRect,
            anchorView: anchorView,
            doc: doc,
            snapshot: snapshot
        )

    }
    private func attachTextView(_ nativeTextView: NSTextView) {
        markdownNSTextView = nativeTextView
        onTextViewAvailable?(nativeTextView)
        if let textView = nativeTextView as? SelectionAwareTextView {
            let onAttachment = textView.onWindowAttachment
            textView.onWindowAttachment = { [weak textView] in
                onAttachment?()
                if let textView { scheduleAnnotationDraftRestore(on: textView) }
            }
        }
        if nativeTextView.window != nil { scheduleAnnotationDraftRestore(on: nativeTextView) }

    }
    private func finalizeSelection(
        _ content: DocumentPresentation, span: Range<Int>, rect trailingRect: NSRect, anchor nativeTextView: NSTextView
    ) {
        let snapshot = content.snapshot
        let doc = content.doc
        guard !content.isReadOnly, let snapshot else { return }
        if let existing = nsPopover, existing.isShown {
            return
        }
        showComposePopover(
            span: span,
            pillRect: trailingRect,
            anchorView: nativeTextView,
            doc: doc,
            snapshot: snapshot
        )

    }
    private func selectionChanged(_ hasSelection: Bool) {
        guard
            transcriptReloadSelectionDeferral.resumeAfterSelectionChange(
                hasSelection: hasSelection
            )
        else { return }
        triggerWatcherReload()

    }
    private func deferSourceUpdate() {
        if markdownNSTextView?.selectedRange().length ?? 0 > 0 {
            transcriptReloadSelectionDeferral.deferReload()
        } else {
            triggerWatcherReload()
        }

    }
    private func registerScrollAnchor(_ capture: @escaping @MainActor () -> Int?, _ scroll: @escaping @MainActor (Int) -> Bool) {
        scrollAnchorCapture = capture
        onRegisterScrollAnchorCapture?(capture) { offset in
            if offset == 0 {
                fragmentLandingGeneration += 1
                pendingScrollAnchor = nil
            }
            return scroll(offset)
        }

    }
    @ViewBuilder private func documentActions(_ content: DocumentPresentation) -> some View {
        let snapshot = content.snapshot
        let doc = content.doc
        Button("Copy") {
            markdownNSTextView?.copy(nil)
        }
        .disabled(
            markdownNSTextView?.selectedRanges.contains {
                $0.rangeValue.length > 0
            } != true
        )

        if !content.isReadOnly && !content.copyModeActive {
            Button("Add Comment") {

                composeFromMenu(content)
            }
            .disabled(snapshot == nil || selectedSourceSpan == nil || content.spanTouchesMark)

            Button(
                content.annotationProjection.documentNote == nil
                    ? "Add Document Note…" : "Document Note…"
            ) {
                guard let snapshot else { return }
                documentNoteSheetDoc = doc
                documentNoteSheetSnapshot = snapshot
            }
            .disabled(snapshot == nil)
        }
        if content.copyModeAvailable {
            Toggle(
                DocumentCopyModePresentation(isCopyMode: isCopyMode).controlTitle,
                isOn: $isCopyMode
            )
        } else {
            Toggle("Hide Resolved Annotations", isOn: $hideResolved)
        }

    }
    private func composeFromMenu(_ content: DocumentPresentation) {
        let doc = content.doc
        let snapshot = content.snapshot
        guard let snapshot,
            let span = selectedSourceSpan, !content.spanTouchesMark
        else { return }
        if let nativeTextView = markdownNSTextView {
            // Anchor to the VISIBLE clip-view centre,
            // not nativeTextView.bounds.midY (which is the full document height and
            // will be offscreen when the document is scrolled). The clip
            // view's visibleRect in text-view coordinates always resolves
            // to somewhere the popover can appear.
            let visibleInTV =
                nativeTextView.enclosingScrollView?
                .contentView.bounds ?? nativeTextView.visibleRect
            let centRect = NSRect(
                x: visibleInTV.midX - 10,
                y: visibleInTV.midY - 10,
                width: 20,
                height: 20
            )
            showComposePopover(
                span: span,
                pillRect: centRect,
                anchorView: nativeTextView,
                doc: doc,
                snapshot: snapshot
            )
        }

    }
}
