import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

extension MarkdownTextViewCoordinator {
    @objc func clipViewFrameDidChange(_ notification: Notification) {
        // Coalesce frame notifications outside AppKit layout, and let the
        // trailing pass read the exact current width. Split drags produce
        // these notifications even without a window live-resize lifecycle.
        guard !geometryPassScheduled else { return }
        geometryPassScheduled = true
        let delay = nextResizeReflowTime - ProcessInfo.processInfo.systemUptime
        if delay > 0 {
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.reflowAfterResize() }
            }
            RunLoop.main.add(timer, forMode: .common)
        } else {
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated { self?.reflowAfterResize() }
            }
        }
    }

    private func reflowAfterResize() {
        // Keep the pass scheduled while resizing the document to swallow
        // synchronous clip notifications caused by legacy scroller changes.
        defer { geometryPassScheduled = false }
        let previousWidth = lastProseWrapWidth
        updateDocumentGeometry()
        if previousWidth != lastProseWrapWidth {
            nextResizeReflowTime = ProcessInfo.processInfo.systemUptime + 0.05
        }
    }

    /// Wide-table overflow. The text container is infinite in both
    /// axes; prose wraps to the pane via per-paragraph `tailIndent` while
    /// table rows run to their natural tab-stop width. The text view's frame
    /// is then computed from actual layout usage — `max(clip width, widest
    /// line)` — so a wide table widens the document (horizontal scroller
    /// appears) and its removal shrinks it back. Nothing self-sizes, so
    /// repeated clip resizes converge in a single pass.
    func updateDocumentGeometry() {
        guard let textView,
            let scrollView = textView.enclosingScrollView,
            let layoutManager = textView.textLayoutManager,
            let storage = textView.textStorage
        else { return }
        // The wrap width derives from the SCROLL VIEW frame, not the clip:
        // clip width shrinks when a legacy vertical scroller appears, and the
        // rewrap itself changes document height (and therefore scroller
        // visibility) — deriving from the clip would make wrap width a
        // function of its own output and oscillate at the threshold. With a
        // stable basis the pass is a converging function of pane size; the
        // legacy allowance is reserved unconditionally so short documents
        // wrap a scroller's-width narrow rather than flicker.
        let scrollerAllowance: CGFloat =
            scrollView.scrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let wrapBasis = scrollView.frame.width - scrollerAllowance
        // A pass that changed no paragraph style cannot move any glyph, so
        // skip the full-document layout + measurement (a height-only resize
        // lands here every frame; forcing whole-doc layout would defeat
        // TextKit 2's incremental laziness on large documents).
        guard applyProseWrapWidth(to: storage, in: textView, clipWidth: wrapBasis) else {
            return
        }
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        resizeTextViewToLayoutUsage(textView, in: scrollView, layoutManager: layoutManager)
    }

    func updateDocumentGeometryAfterFold(in textView: NSTextView) {
        guard let scrollView = textView.enclosingScrollView,
            let layoutManager = textView.textLayoutManager
        else { return }
        // A local edit preserves unaffected fragments, but usage bounds still
        // estimate the tail until layout has reached the end of the document.
        // Measure settled layout so the scroll extent reflects this fold.
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        resizeTextViewToLayoutUsage(textView, in: scrollView, layoutManager: layoutManager)
    }

    private func resizeTextViewToLayoutUsage(
        _ textView: NSTextView,
        in scrollView: NSScrollView,
        layoutManager: NSTextLayoutManager
    ) {
        let clip = scrollView.contentView
        let usage = layoutManager.usageBoundsForTextContainer
        let inset = textView.textContainerInset
        let size = NSSize(
            width: max(clip.bounds.width, usage.maxX + inset.width * 2),
            height: usage.maxY + inset.height * 2
        )
        if textView.frame.size != size {
            textView.setFrameSize(size)
        }
        updateStickyHeader()
    }

    /// Stamps `tailIndent` on every non-table paragraph so prose (including
    /// code blocks — their wrap behavior is unchanged from the width-tracking
    /// era) breaks at the pane edge inside the infinite container. Table-row
    /// paragraphs are left alone: their natural width IS the overflow.
    /// Returns whether anything could have changed (wrap width moved or the
    /// storage is fresh); false means no glyph moved and callers can skip
    /// re-measuring.
    func applyProseWrapWidth(
        to storage: NSMutableAttributedString, in textView: NSTextView, clipWidth: CGFloat
    ) -> Bool {
        // Floor of 80pt: at sliver pane widths the computed value would go
        // non-positive, and a tailIndent ≤ 0 means "distance from the trailing
        // margin" — the infinite container edge, i.e. no wrapping at all.
        let width = max(clipWidth - textView.textContainerInset.width * 2, 80)
        guard width != lastProseWrapWidth else { return false }
        lastProseWrapWidth = width
        applyProseWrapWidth(to: storage, in: textView, width: width)
        return true
    }

    func applyProseWrapWidth(
        to storage: NSMutableAttributedString,
        in textView: NSTextView,
        width: CGFloat,
        editedRange: NSRange? = nil
    ) {
        // Empty storage has no paragraphs to stamp but still needs measuring:
        // a wide document replaced by an empty one must shrink the frame back,
        // and `lastProseWrapWidth == nil` (fresh storage) reaches here even
        // when the width itself didn't move.
        guard storage.length > 0 else { return }

        let sourceText = storage.string as NSString
        storage.beginEditing()
        // Fold edits start and end inside existing paragraphs. Resolve their
        // boundaries in live storage so heading reserves and separator styles
        // match a full rebuild, including a zero-length collapse.
        let paragraphs =
            editedRange.map { sourceText.paragraphRange(for: $0) }
            ?? NSRange(location: 0, length: sourceText.length)
        var location = paragraphs.location
        while location < NSMaxRange(paragraphs) {
            let paragraph = sourceText.paragraphRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(paragraph)
            guard paragraph.length > 0 else { break }
            // Check the whole paragraph for grid membership: a row can open
            // with a synthetic separator run that carries no grid attribute.
            var isTableRow = false
            storage.enumerateAttribute(.tableCellGrid, in: paragraph, options: []) { value, _, stop in
                if value != nil {
                    isTableRow = true
                    stop.pointee = true
                }
            }
            if isTableRow { continue }
            // A branch-changes file heading keeps the counts badge's strip
            // clear, so a long path wraps instead of running under it.
            let isSectionHeading =
                storage.attribute(.diffSectionKey, at: paragraph.location, effectiveRange: nil) != nil
            let paragraphWidth =
                isSectionHeading
                ? max(width - MarkdownAttributedStringBuilder.sectionHeadingTrailingReserve, 80)
                : width
            let existing =
                storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil)
                as? NSParagraphStyle
            // Copy-on-write: preserve whatever styling the paragraph already
            // carries and change only the wrap width.
            let style =
                (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            style.tailIndent = paragraphWidth
            storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
        storage.endEditing()
    }

}
