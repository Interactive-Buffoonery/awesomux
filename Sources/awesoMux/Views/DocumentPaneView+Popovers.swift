import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

extension DocumentPaneView {

    // MARK: - Popover presentation

    func showCommentPopover(
        markID: String,
        pillRect: NSRect,
        anchorView: NSView,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot
    ) {
        guard let annotation = doc.annotation(id: markID),
            let displayNumber = doc.displayNumber(for: markID)
        else { return }
        let quotedText = doc.runs.filter { $0.markID == markID }.map(\.text).joined()
        annotationDraft = nil

        nsPopover?.close()
        nsPopover = nil

        let popover = NSPopover()
        popover.behavior = .transient
        let hosting = NSHostingController(
            rootView: FullCommentPopover(
                displayNumber: displayNumber,
                annotation: annotation,
                quotedText: quotedText,
                onEdit: { [weak popover] newNote in
                    let outcome = await updateAnnotationPayload(
                        id: markID,
                        payload: newNote,
                        doc: doc,
                        snapshot: snapshot
                    )
                    if outcome == .saved {
                        popover?.close()
                        TerminalAccessibilityAnnouncer.announce(
                            String(localized: "Annotation updated", comment: "VoiceOver announcement after editing an annotation's note")
                        )
                    }
                    return outcome
                },
                onDelete: { [weak popover] in
                    let outcome = await deleteAnnotation(id: markID, doc: doc, snapshot: snapshot)
                    if outcome == .saved {
                        popover?.close()
                        TerminalAccessibilityAnnouncer.announce(
                            String(localized: "Annotation deleted", comment: "VoiceOver announcement after deleting an annotation")
                        )
                    }
                    return outcome
                },
                onSetStatus: { [weak popover] status in
                    let outcome = await setAnnotationStatus(
                        id: markID,
                        status: status,
                        doc: doc,
                        snapshot: snapshot
                    )
                    if outcome == .saved {
                        popover?.close()
                        TerminalAccessibilityAnnouncer.announce(
                            status == .resolved
                                ? String(
                                    localized: "Annotation resolved", comment: "VoiceOver announcement after marking an annotation resolved"
                                )
                                : String(localized: "Annotation reopened", comment: "VoiceOver announcement after reopening an annotation")
                        )
                    }
                    return outcome
                },
                onReply: { [weak popover] reply in
                    let outcome = await replyToAnnotation(
                        id: markID,
                        reply: reply,
                        doc: doc,
                        snapshot: snapshot
                    )
                    if outcome == .saved {
                        popover?.close()
                        TerminalAccessibilityAnnouncer.announce(
                            annotation.status == .resolved
                                ? String(
                                    localized: "Reply added, annotation reopened",
                                    comment: "VoiceOver announcement after replying to a resolved annotation, which reopens it")
                                : String(localized: "Reply added", comment: "VoiceOver announcement after replying to an annotation")
                        )
                    }
                    return outcome
                },
                allowsEditing: pane.isEditable,
                onSubmissionChanged: { [weak popover] isSubmitting in
                    popover?.behavior = AnnotationPopoverLifecycle.behavior(
                        isSubmitting: isSubmitting
                    )
                },
                annotationHandoff: annotationHandoffProvider?(),
                onSendToAgent: { [weak popover] in
                    popover?.close()
                    onSendAnnotation(markID, doc.openAnnotationIDs)
                }
            ))
        // Size the popover to the SwiftUI content's intrinsic height. Without this,
        // NSPopover uses a fixed default content size, leaving a short note floating
        // in a large empty box.
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.show(relativeTo: pillRect, of: anchorView, preferredEdge: .maxY)
        nsPopover = popover
        Self.activeCommentPopover = popover

        // Restore first responder to the text view when the popover
        // closes. NSPopover with .transient behavior can steal first responder from the
        // SwiftUI TextField inside it, which would leave the adjacent ghostty terminal
        // blanked (the split-collapse first-responder bug). Explicitly returning
        // focus to the document's text view on dismiss ensures the terminal is never
        // left without a first responder.
        registerPopoverFirstResponderRestore(popover)
    }

    func scheduleAnnotationDraftRestore(on textView: NSTextView) {
        RunLoop.main.perform(inModes: [.common]) { [weak textView] in
            MainActor.assumeIsolated {
                guard let textView, textView.window != nil, !textView.isHiddenOrHasHiddenAncestor,
                    let draft = takeAnnotationDraft?()
                else { return }
                let visible = textView.visibleRect
                var anchor = NSRect(x: visible.midX, y: visible.midY, width: 1, height: 1)
                if renderedDoc?.source == draft.document.source, let selection = draft.selection,
                    selection.length > 0, NSMaxRange(selection) <= textView.string.utf16.count
                {
                    textView.setSelectedRange(selection)
                    if let rect = CommentBadgeOverlay.glyphTrailingRectInTextView(lastCharOf: selection, in: textView),
                        visible.intersects(rect)
                    {
                        anchor = rect
                    }
                }
                showComposePopover(
                    span: draft.span,
                    pillRect: anchor,
                    anchorView: textView,
                    doc: draft.document,
                    snapshot: draft.snapshot,
                    editor: draft.editor
                )
            }
        }
    }

    func showComposePopover(
        span: Range<Int>,
        pillRect: NSRect,
        anchorView: NSView,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot,
        editor: ComposeCommentPopover.Draft = .init()
    ) {
        if SelectionSourceMapping.spanTouchesExistingMark(span, in: doc) {
            showNestedMarkAlert(span: span, doc: doc)
            return
        }

        nsPopover?.close()
        nsPopover = nil

        annotationDraft = AnnotationDraft(
            span: span,
            selection: (anchorView as? NSTextView)?.selectedRange(),
            document: doc,
            snapshot: snapshot,
            editor: editor
        )
        let popover = NSPopover()
        popover.behavior = .transient
        let hosting = NSHostingController(
            rootView: ComposeCommentPopover(
                onSave: { [weak popover] note, intent in
                    let outcome = await insertAnnotation(
                        span: span,
                        intent: intent,
                        payload: note,
                        doc: doc,
                        snapshot: snapshot
                    )
                    if outcome == .saved {
                        popover?.close()
                        TerminalAccessibilityAnnouncer.announce(
                            String(localized: "Annotation added", comment: "VoiceOver announcement after adding a new annotation")
                        )
                    }
                    return outcome
                },
                onCancel: { [weak popover] in
                    popover?.close()
                },
                onSubmissionChanged: { [weak popover] isSubmitting in
                    popover?.behavior = AnnotationPopoverLifecycle.behavior(
                        isSubmitting: isSubmitting
                    )
                },
                draftState: editor
            ))
        popover.contentViewController = hosting
        hosting.view.layoutSubtreeIfNeeded()
        popover.contentSize = hosting.view.fittingSize
        hosting.sizingOptions = [.preferredContentSize]
        popover.show(relativeTo: pillRect, of: anchorView, preferredEdge: .maxY)
        nsPopover = popover
        Self.activeCommentPopover = popover

        // Same first-responder restore as showCommentPopover.
        registerPopoverFirstResponderRestore(popover)
    }

    /// Registers a one-shot NSPopover.willCloseNotification observer that restores
    /// first responder to the markdown text view when the popover dismisses.
    /// Without this, the SwiftUI TextField inside the popover holds first responder
    /// at close time, leaving any adjacent ghostty terminal unable to reclaim focus.
    private func registerPopoverFirstResponderRestore(_ popover: NSPopover) {
        // Stash the observer token AND the text view in one @unchecked Sendable box so
        // the @Sendable observer closure captures only the box — never a raw
        // non-Sendable NSTextView, which trips Swift 6's "capture of non-Sendable type"
        // diagnostic even though queue:.main guarantees same-thread delivery.
        let box = ObserverBox()
        box.textView = markdownNSTextView
        box.token = NotificationCenter.default.addObserver(
            forName: NSPopover.willCloseNotification,
            object: popover,
            queue: .main
        ) { [box] _ in
            // queue: .main guarantees main-thread delivery.
            MainActor.assumeIsolated {
                let nativeTextView = box.textView
                nativeTextView?.window?.makeFirstResponder(nativeTextView)
                if let observerToken = box.token {
                    NotificationCenter.default.removeObserver(observerToken)
                    box.token = nil
                }
            }
        }
    }

    /// Thread-safe box for the observer token + the text view so they can be captured
    /// by reference in a `@Sendable` closure without violating Sendable requirements.
    /// Access is always gated on `queue: .main`.
    private final class ObserverBox: @unchecked Sendable {
        var token: NSObjectProtocol?
        weak var textView: NSTextView?
    }
}
