import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

extension MarkdownTextViewCoordinator {
    /// Called after `super.mouseDown`'s internal tracking loop has committed
    /// the drag selection. Map the stable range to a source span and fire
    /// `onSelectionFinalized` only when it does not touch an existing mark.
    ///
    /// The SwiftUI `selectionTouchesMark` binding can lag by one update cycle.
    /// Use the current range's span-based check rather than rejecting a fresh
    /// selection on a stale binding.
    @MainActor
    func handleSelectionFinished(in textView: NSTextView) {
        // Unlike selectionTouchesMark, this state is authoritative for whether
        // snapshot-backed annotation actions can run during a cached render gap.
        guard annotationsInteractive else { return }
        let range = textView.selectedRange()
        guard range.length > 0, let doc = lastDoc else { return }
        let utf16Range = range.location..<(range.location + range.length)
        guard let span = SelectionSourceMapping.sourceSpan(forSelectedUTF16: utf16Range, in: doc) else { return }
        // Use the accurate span-based mark check — don't rely on the potentially-lagging binding.
        if SelectionSourceMapping.spanTouchesExistingMark(span, in: doc) { return }
        // Ensure layout before computing the trailing rect so
        // glyphTrailingRectInTextView doesn't return nil on a freshly-laid-out doc.
        if let layoutManager = textView.textLayoutManager {
            layoutManager.ensureLayout(for: layoutManager.documentRange)
        }
        // Compute trailing glyph rect for anchoring.
        let trailingRect: NSRect
        if let rect = CommentBadgeOverlay.glyphTrailingRectInTextView(lastCharOf: range, in: textView) {
            trailingRect = rect
        } else {
            // Fallback: anchor to the selection's visible bounding rect so the composer
            // still appears even when the layout manager can't return a precise glyph rect.
            let screenRect = textView.firstRect(forCharacterRange: range, actualRange: nil)
            guard
                let textViewRect = CommentBadgeOverlay.textViewRect(
                    fromScreenRect: screenRect, in: textView
                )
            else { return }
            trailingRect = textViewRect
        }
        onSelectionFinalized?(span, trailingRect, textView)
    }

    // MARK: - Selection

    @MainActor
    func textViewDidChangeSelection(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        guard !isReplacingTextStorage else { return }
        publishSelectionState(in: textView)
    }

    func publishSelectionState(in textView: NSTextView) {
        let range = textView.selectedRange()
        let sourceSpan: Range<Int>? = {
            guard range.length > 0, let doc = lastDoc else { return nil }
            let utf16Range = range.location..<(range.location + range.length)
            return SelectionSourceMapping.sourceSpan(forSelectedUTF16: utf16Range, in: doc)
        }()
        pendingSelectionPublication = (sourceSpan, range.length > 0)
        guard !selectionPublicationScheduled else { return }
        selectionPublicationScheduled = true
        DispatchQueue.main.async {
            self.selectionPublicationScheduled = false
            guard let publication = self.pendingSelectionPublication else { return }
            self.pendingSelectionPublication = nil
            self.selectedSourceSpan = publication.sourceSpan
            guard publication.hasSelection != self.lastPublishedSelectionState else { return }
            self.lastPublishedSelectionState = publication.hasSelection
            self.onSelectionChanged?(publication.hasSelection)
        }
    }

    // MARK: - Link clicks

    /// Routes a clicked link through `MarkdownLinkRouting`.
    ///
    /// `.document(url)` — opens via `onOpenDocumentLink` so the new tab inherits
    /// this document's terminal association; falls back to the
    /// static `GhosttyRuntime.openDocumentHandler` path when unset.
    ///
    /// `.external(url)` — routes through `GhosttyRuntime.openURL`, which runs the
    /// full `URLClassifier` + block-confirm modal pipeline.
    ///
    /// Returning `true` suppresses NSTextView's default `NSWorkspace.open`.
    @MainActor
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else {
            return true
        }
        switch MarkdownLinkRouting.route(url) {
        case .document(let docURL):
            if let onOpenDocumentLink {
                onOpenDocumentLink(docURL)
            } else {
                GhosttyRuntime.openURL(docURL)
            }
        case .external(let extURL):
            GhosttyRuntime.openURL(extURL)
        }
        return true
    }

    // MARK: - Scroll anchor

    /// Reads the UTF-8 source offset of the top visible glyph in the scroll view.
    func scrollAnchorSourceOffset() -> Int? {
        guard let textView,
            let scrollView = textView.enclosingScrollView,
            let attr = currentAttr,
            attr.length > 0
        else { return nil }

        let clipBounds = scrollView.contentView.bounds
        let topY = clipBounds.minY
        guard topY > 1 else { return nil }

        guard let layoutManager = textView.textLayoutManager,
            let contentStorage = textView.textContentStorage
        else { return nil }

        let inset = textView.textContainerInset
        let topInContainer = topY - inset.height

        var foundUTF16: Int?
        // Start at the visible paragraph even deep into a transcript. A
        // point in paragraph spacing can miss, so keep the full walk as a fallback.
        let first = layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, topInContainer)))
        layoutManager.enumerateTextLayoutFragments(
            from: first?.rangeInElement.location ?? layoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            let fragFrame = fragment.layoutFragmentFrame
            guard fragFrame.maxY > topInContainer else { return true }
            for lineFragment in fragment.textLineFragments {
                let lineFrame = lineFragment.typographicBounds.offsetBy(
                    dx: fragFrame.origin.x, dy: fragFrame.origin.y
                )
                guard lineFrame.maxY > topInContainer else { continue }
                let localPoint = NSPoint(x: 0, y: max(0, topInContainer - fragFrame.origin.y))
                let lineIdx = lineFragment.characterIndex(for: localPoint)
                let absOffset = contentStorage.offset(
                    from: contentStorage.documentRange.location,
                    to: fragment.rangeInElement.location
                )
                foundUTF16 = absOffset + lineIdx
                return false
            }
            return false
        }

        guard let utf16Idx = foundUTF16, utf16Idx < attr.length,
            let doc = lastDoc
        else { return nil }
        // Map the glyph to its intra-run byte offset so a scroll anchor inside
        // a long paragraph does not snap to its start.
        return SelectionSourceMapping.sourceOffset(forRenderedUTF16: utf16Idx, in: doc)
    }

    /// Scrolls the text view so the line containing `sourceOffset` is at the top.
    @discardableResult
    func scrollToSourceOffset(_ targetOffset: Int) -> Bool {
        guard let textView,
            let attr = currentAttr,
            attr.length > 0,
            let doc = lastDoc
        else { return false }

        let mapped: Int
        if targetOffset == 0 {
            mapped = 0
        } else {
            guard
                let sourceMapped = SelectionSourceMapping.renderedUTF16Offset(
                    forSourceOffset: targetOffset, in: doc
                )
            else { return false }
            mapped = sourceMapped
        }
        // The preceding-run fallback can return the rendered end of the last run
        // (== attr.length); clamp so the location/fragment lookup below stays valid.
        let idx = min(mapped, attr.length - 1)

        guard let layoutManager = textView.textLayoutManager,
            let contentStorage = textView.textContentStorage
        else { return false }

        guard
            let location = contentStorage.location(
                contentStorage.documentRange.location,
                offsetBy: idx
            )
        else { return false }

        // A TextKit 2 layout fragment spans a whole paragraph, so
        // fragment.minY alone would restore to the paragraph start no matter how
        // precise the byte offset is. Descend to the text LINE fragment that
        // contains the mapped index — the mirror of the capture-side line walk
        // in scrollAnchorSourceOffset().
        var targetY: CGFloat?
        layoutManager.enumerateTextLayoutFragments(
            from: location,
            options: [.ensuresLayout]
        ) { fragment in
            let fragFrame = fragment.layoutFragmentFrame
            targetY = fragFrame.minY
            let fragStart = contentStorage.offset(
                from: contentStorage.documentRange.location,
                to: fragment.rangeInElement.location
            )
            let localIdx = idx - fragStart
            for lineFragment in fragment.textLineFragments
            where NSLocationInRange(localIdx, lineFragment.characterRange) {
                targetY = fragFrame.origin.y + lineFragment.typographicBounds.minY
                break
            }
            return false
        }

        guard let anchorY = targetY else { return false }

        let inset = textView.textContainerInset
        let scrollY = max(0, anchorY + inset.height - 4)
        // Preserve the horizontal position: the source anchor is a vertical
        // concept, and wide tables give the document a real
        // horizontal range — snapping x to 0 on every reload would yank a
        // user off the column they were inspecting. The clip view clamps the
        // carried-over x if the new content is narrower.
        let currentX = textView.enclosingScrollView?.contentView.bounds.origin.x ?? 0
        textView.scroll(NSPoint(x: currentX, y: scrollY))
        return true
    }

}
