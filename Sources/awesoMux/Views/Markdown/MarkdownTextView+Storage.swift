import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

extension MarkdownTextView {

    struct StorageUpdate {
        let docSourceChanged: Bool
        let foldChanged: Bool
        let canIncrementallyEditFold: Bool
        var didReplaceTextStorage = false
        var didIncrementallyEditFoldStorage = false
        var didUpdateAnnotationVisibility = false
        var didDeferSourceUpdate = false
        var foldViewportAnchor: Int?

    }
    func updateStorage(in textView: NSTextView, context: Context) -> StorageUpdate {
        // Only re-build the attributed string when baked-in attributes change.
        // Text color and relative link base are part of the attributed string (not
        // post-passes like highlights), so changes must trigger a full rebuild just
        // like a source change.
        let textColorChanged =
            context.coordinator.lastTextColor != textColor
            || context.coordinator.lastTerminalBackground != terminalBackground
        let linkBaseChanged =
            context.coordinator.lastRelativeLinkBaseURL != relativeLinkBaseURL
            || context.coordinator.lastRemoteDocumentLinkIdentity != remoteDocumentLinkIdentity
        let documentLinkPolicyChanged =
            context.coordinator.lastAllowsDocumentLinks != allowsDocumentLinks
        // Capture before the coordinator's last* fields are overwritten below.
        // `docSourceChanged` = the document content actually changed (a reload).
        // `sourceChanged` additionally covers a textColor restyle, which must rebuild
        // the attributed string (color is baked in) and recompute badges (relayout) —
        // but must NOT re-fire the scroll anchor, or a theme switch would jump the
        // user back to a stale pendingScrollAnchor left over from the last reload.
        // String equality hides normalization-only rewrites that change source offsets.
        // Source comparison is O(source bytes) per update.
        let docSourceChanged = !(context.coordinator.lastSource?.utf8.elementsEqual(doc.source.utf8) ?? false)
        // The index term is not redundant with the source: a refresh can
        // reproduce an identical source under a changed index, and skipping the
        // rebuild there would leave `lastDoc` and the heading attributes stale.
        // `lastSectionIndex != sectionIndex` runs on EVERY pass, including a
        // per-selection-event one, and the index carries a section per changed
        // file. It stays near-free only because the same `@State` instance is
        // handed down each pass, so Array's buffer-identity fast path settles it
        // without touching an element.
        let foldChanged =
            context.coordinator.lastCollapsedSections != collapsedSections
            || context.coordinator.lastSectionIndex != sectionIndex
        let highlightChanged = context.coordinator.lastHighlightColor != highlightColor
        let sourceChanged =
            docSourceChanged || textColorChanged || linkBaseChanged || documentLinkPolicyChanged
            || foldChanged
        let hiddenChanged = context.coordinator.lastHiddenAnnotationIDs != hiddenAnnotationIDs
        let canIncrementallyEditFold =
            foldChanged
            && !docSourceChanged
            && !textColorChanged
            && !linkBaseChanged
            && !documentLinkPolicyChanged
            && !highlightChanged
            && context.coordinator.lastSectionIndex == sectionIndex

        var update = StorageUpdate(
            docSourceChanged: docSourceChanged, foldChanged: foldChanged, canIncrementallyEditFold: canIncrementallyEditFold)
        if sourceChanged {
            replaceSource(in: textView, context: context, update: &update)
        } else if highlightChanged {
            refreshHighlights(in: textView, context: context, update: &update)
        } else if hiddenChanged {
            refreshVisibility(in: textView, context: context, update: &update)
        }
        return update
    }
    private func refreshHighlights(in textView: NSTextView, context: Context, update: inout StorageUpdate) {
        // A theme/accent change updates the stored base colors. This is rare;
        // visibility changes below stay entirely in TextKit 2's rendering layer.
        if let mutableAttr = context.coordinator.currentAttr {
            if context.coordinator.updateBaseAnnotationHighlights(
                in: textView,
                highlightColor: highlightColor,
                resolvedIDs: doc.resolvedAnnotationIDs
            ) {
                update.didUpdateAnnotationVisibility = context.coordinator.updateAnnotationVisibility(
                    in: textView,
                    hiddenIDs: hiddenAnnotationIDs,
                    resettingExistingOverrides: true
                )
            } else {
                // Defensive recovery for an unexpected coordinator/storage
                // mismatch. Preserve the established full-replacement path.
                MarkdownAttributedStringBuilder.applyHighlights(
                    mutableAttr,
                    highlightColor: highlightColor,
                    resolvedIDs: doc.resolvedAnnotationIDs,
                    hiddenIDs: hiddenAnnotationIDs
                )
                let selectedRange = textView.selectedRange()
                context.coordinator.replaceTextStorage(
                    mutableAttr,
                    in: textView,
                    preserving: selectedRange.length > 0 ? selectedRange : nil
                )
                update.didReplaceTextStorage = true
                context.coordinator.noteStorageReplaced()
            }
            context.coordinator.publishSelectionState(in: textView)
        }

    }
    private func refreshVisibility(in textView: NSTextView, context: Context, update: inout StorageUpdate) {
        if context.coordinator.updateAnnotationVisibility(
            in: textView,
            hiddenIDs: hiddenAnnotationIDs
        ) {
            update.didUpdateAnnotationVisibility = true
        } else if let mutableAttr = context.coordinator.currentAttr {
            // TextKit 1 fallback retains the established replacement path.
            MarkdownAttributedStringBuilder.applyHighlights(
                mutableAttr,
                highlightColor: highlightColor,
                resolvedIDs: doc.resolvedAnnotationIDs,
                hiddenIDs: hiddenAnnotationIDs
            )
            let selectedRange = textView.selectedRange()
            context.coordinator.replaceTextStorage(
                mutableAttr,
                in: textView,
                preserving: selectedRange.length > 0 ? selectedRange : nil
            )
            update.didReplaceTextStorage = true
            context.coordinator.noteStorageReplaced()
            context.coordinator.publishSelectionState(in: textView)
        }

    }
    private func replaceSource(in textView: NSTextView, context: Context, update: inout StorageUpdate) {
        // What is actually laid out. `doc` stays the identity/annotation
        // source: folding changes neither `source` nor the annotation set.
        // Computed here, not per pass: every consumer is in this branch, and
        // a selection change during a drag must not pay for a whole fold.
        let displayDoc = Self.foldedDocument(
            doc, index: sectionIndex, collapsed: collapsedSections)
        let attr = attributedString(for: displayDoc)
        // Apply highlight backgrounds before setting the text storage.
        // applyHighlights mutates attr in place — no characters inserted.
        // Always wrap in a fresh NSMutableAttributedString so coordinator.currentAttr
        // and the value we hand to textStorage are guaranteed to be the same instance.
        let mutableAttr = NSMutableAttributedString(attributedString: attr)
        MarkdownAttributedStringBuilder.applyHighlights(
            mutableAttr,
            highlightColor: highlightColor,
            resolvedIDs: doc.resolvedAnnotationIDs
        )
        let selectedRange = textView.selectedRange()
        let canPreserveSelection = TextStorageSelectionPreservation.canPreserve(
            selection: selectedRange,
            current: textView.textStorage ?? NSAttributedString(),
            replacement: mutableAttr
        )
        let shouldDeferSourceUpdate =
            update.docSourceChanged && protectsSelectionDuringSourceUpdates
            && selectedRange.length > 0 && !canPreserveSelection

        if shouldDeferSourceUpdate {
            update.didDeferSourceUpdate = true
            // No rebuild this pass, so nothing consumes the offset a heading
            // click just recorded; keeping it would re-anchor a later,
            // unrelated fold to a stale scroll position.
            context.coordinator.pendingSectionReanchor = nil
            context.coordinator.publishSourceUpdateDeferred()

            return
        }
        let preservedRange = selectionAfterUpdate(
            selectedRange, canPreserveSelection: canPreserveSelection, replacementLength: mutableAttr.length, context: context,
            update: update)
        replaceStorage(mutableAttr, in: textView, preserving: preservedRange, context: context, update: &update)
        context.coordinator.lastSource = doc.source
        context.coordinator.lastTextColor = textColor
        context.coordinator.lastTerminalBackground = terminalBackground
        context.coordinator.lastRelativeLinkBaseURL = relativeLinkBaseURL
        context.coordinator.lastRemoteDocumentLinkIdentity = remoteDocumentLinkIdentity
        context.coordinator.lastAllowsDocumentLinks = allowsDocumentLinks
        context.coordinator.lastCollapsedSections = collapsedSections
        context.coordinator.lastSectionIndex = sectionIndex
        // The folded document, deliberately: run geometry for selection
        // mapping and for both scroll-anchor helpers must describe what
        // is on screen. `scrollAnchorSourceOffset()` therefore captures
        // against the folded runs, and the tab-switch restore replays it
        // against the same collapsed set from `DocumentTabMemory`, so a
        // captured offset always lands on a visible run.
        context.coordinator.lastDoc = displayDoc

        applyVisibility(mutableAttr, in: textView, preserving: preservedRange, context: context, update: &update)
        context.coordinator.sourceUpdateDidApply()
        context.coordinator.publishSelectionState(in: textView)

        // Source-anchored scroll — only on a real content reload, never on
        // a textColor-only restyle (which would re-apply a stale anchor).
        //
        // A pass that reloads AND folds has two claims on the viewport.
        // The clicked heading wins: this anchor lands a runloop later and
        // would otherwise override the re-anchor performed synchronously
        // below.
        let foldOwnsViewport =
            update.foldChanged && context.coordinator.pendingSectionReanchor != nil
        if update.docSourceChanged, !foldOwnsViewport, let anchor = scrollAnchorOffset {
            DispatchQueue.main.async {
                context.coordinator.scrollToSourceOffset(anchor)
            }
        }

    }
    private func selectionAfterUpdate(
        _ selectedRange: NSRange, canPreserveSelection: Bool, replacementLength: Int, context: Context, update: StorageUpdate
    ) -> NSRange? {
        let preservedRange: NSRange?
        if update.foldChanged {
            // A fold moves every offset below it, so the old UTF-16
            // range has to be transformed rather than reused. The
            // transform is arithmetic over the SAME base document, so a
            // pass that also reloaded the source, or re-derived the
            // index, has no old geometry to transform and clears
            // instead.
            let sameBase =
                !update.docSourceChanged && context.coordinator.lastSectionIndex == sectionIndex
            preservedRange =
                sameBase
                ? Self.preservedSelectionRange(
                    selectedRange,
                    in: doc,
                    index: sectionIndex,
                    collapsedSections: (from: context.coordinator.lastCollapsedSections, to: collapsedSections),
                    replacementLength: replacementLength
                )
                : NSRange(location: 0, length: 0)
        } else {
            preservedRange =
                selectedRange.length > 0
                    && (!update.docSourceChanged || protectsSelectionDuringSourceUpdates)
                    && canPreserveSelection
                ? selectedRange : nil
        }

        return preservedRange
    }
    private func replaceStorage(
        _ mutableAttr: NSMutableAttributedString, in textView: NSTextView, preserving preservedRange: NSRange?, context: Context,
        update: inout StorageUpdate
    ) {
        // A fold with no heading anchor (Collapse All, or a remount into
        // a different collapsed set) still has to keep the viewport put.
        if update.foldChanged, context.coordinator.pendingSectionReanchor == nil {
            update.foldViewportAnchor = context.coordinator.scrollAnchorSourceOffset()
        }
        if update.canIncrementallyEditFold,
            let sectionIndex,
            let edit = Self.foldTextEdit(
                in: doc,
                index: sectionIndex,
                from: context.coordinator.lastCollapsedSections,
                to: collapsedSections
            )
        {
            update.didIncrementallyEditFoldStorage = context.coordinator.replaceTextStorageForFold(
                mutableAttr,
                edit: edit,
                in: textView,
                preserving: preservedRange
            )
        }
        if !update.didIncrementallyEditFoldStorage {
            context.coordinator.replaceTextStorage(
                mutableAttr,
                in: textView,
                preserving: preservedRange
            )
            // A fresh storage carries no tailIndent — rewrap + resize now.
            context.coordinator.noteStorageReplaced()
        }
        update.didReplaceTextStorage = true

    }
    private func applyVisibility(
        _ mutableAttr: NSMutableAttributedString, in textView: NSTextView, preserving preservedRange: NSRange?, context: Context,
        update: inout StorageUpdate
    ) {
        if !context.coordinator.updateAnnotationVisibility(
            in: textView,
            hiddenIDs: hiddenAnnotationIDs,
            resettingExistingOverrides: true
        ) {
            // TextKit 1 fallback: bake visibility into the storage.
            MarkdownAttributedStringBuilder.applyHighlights(
                mutableAttr,
                highlightColor: highlightColor,
                resolvedIDs: doc.resolvedAnnotationIDs,
                hiddenIDs: hiddenAnnotationIDs
            )
            context.coordinator.replaceTextStorage(
                mutableAttr,
                in: textView,
                preserving: preservedRange
            )
            context.coordinator.noteStorageReplaced()
            update.didIncrementallyEditFoldStorage = false
        }

    }

}
