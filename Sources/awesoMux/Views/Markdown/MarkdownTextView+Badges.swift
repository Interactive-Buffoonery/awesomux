import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

extension MarkdownTextView {

    func updateOverlay(in textView: NSTextView, context: Context, update: StorageUpdate, base: NSColor, hairlineColor: NSColor) {
        // Reposition and update callbacks on the badge overlay.
        // The overlay autoresizes with the text view's bounds (it's a subview), so we
        // don't reset its frame here. Its space == the text view's flipped space.
        if let overlay = context.coordinator.badgeOverlay {
            overlay.annotationsInteractive = annotationsInteractive
            overlay.onPillClicked = onPillClicked
            overlay.onAddPillClicked = onAddPillClicked

            // Section chrome inputs must be set before updateBadges — it reads
            // them to resolve the heading rows. The per-section dictionaries and
            // the palette are rebuilt only on a replace: every input that can
            // change them forces one, so a selection-only pass skips the work.
            if update.didReplaceTextStorage {
                overlay.sectionCounts = sectionIndex.map { index in
                    Dictionary(
                        uniqueKeysWithValues: index.sections.map {
                            ($0.key, ($0.added, $0.removed))
                        })
                }
                overlay.sectionTitles =
                    sectionIndex.map { index in
                        Dictionary(uniqueKeysWithValues: index.sections.map { ($0.key, $0.title) })
                    } ?? [:]
                overlay.foldableKeys =
                    sectionIndex.map { Set($0.sections.filter(\.isFoldable).map(\.key)) } ?? []
                let palette = MarkdownAttributedStringBuilder.DiffPalette(
                    terminalBackground: terminalBackground)
                overlay.addedCountColor = palette.added
                overlay.removedCountColor = palette.removed
                overlay.hunkRuleColor = hairlineColor
                overlay.chevronColor = base
            }
            overlay.collapsedSections = collapsedSections
            overlay.onSectionToggled = { [weak coordinator = context.coordinator] key in
                coordinator?.handleSectionToggle(key)
            }

            refreshBadges(overlay, in: textView, context: context, update: update)

            // Compute add pill position from the trailing edge of the current selection,
            // in text-view (== overlay) space. Suppressed when the selection overlaps an
            // existing mark, or when there is no selection / no window yet.
            // Also require the selection to map to a valid single-cell/single-block
            // source span. A cross-cell (or cross-block) drag is rejected by
            // sourceSpan → nil; without this guard the add pill would still appear and
            // then do nothing when clicked, since the compose flow has no span to wrap.
            let selRange = textView.selectedRange()
            let hasValidSpan: Bool = {
                guard selRange.length > 0, let doc = context.coordinator.lastDoc else { return false }
                let utf16 = selRange.location..<(selRange.location + selRange.length)
                return SelectionSourceMapping.sourceSpan(forSelectedUTF16: utf16, in: doc) != nil
            }()
            // window != nil: firstRect(forCharacterRange:) needs a materialized
            // window; without one the rect converts to nil anyway, so skip the
            // screen-coordinate round-trip on this hot idempotent path.
            if !selectionTouchesMark, hasValidSpan, textView.window != nil {
                let trailingRect = CommentBadgeOverlay.glyphTrailingRectInTextView(
                    lastCharOf: selRange, in: textView
                )
                overlay.updateAddPill(trailingRect: trailingRect)
            } else {
                overlay.updateAddPill(trailingRect: nil)
            }
        }
    }

    private func refreshBadges(_ overlay: CommentBadgeOverlay, in textView: NSTextView, context: Context, update: StorageUpdate) {
        // Recompute badge positions only when the text was re-laid-out this pass
        // (source/textColor rebuild or highlight re-apply — both setAttributedString).
        // A selection-only update doesn't move any glyphs, so skipping the full
        // ensureLayout pass here avoids forcing a whole-document layout per selection
        // event; the add-pill below still follows the selection on every update.
        // After setAttributedString, TextKit 2 has scheduled but
        // not yet completed layout. glyphTrailingRectInTextView uses firstRect(for:),
        // which depends on finalized layout — if called too early it returns .zero and
        // the pill is skipped. Force a layout pass first so the pill positions are
        // correct, then dispatch an async recompute for layout that settles afterward.
        if update.didReplaceTextStorage, let attr = context.coordinator.currentAttr {
            // Guard the layout-manager unwrap: a `!` in the argument is evaluated
            // before `?.` can short-circuit, so a TextKit-1 fallback (nil layout
            // manager) would crash. Bind it once instead.
            if !update.didIncrementallyEditFoldStorage,
                let layoutManager = textView.textLayoutManager
            {
                layoutManager.ensureLayout(for: layoutManager.documentRange)
            }
            // Badge ordinals for VoiceOver ("Comment 2") come from the doc's
            // span-annotation order, matching the popover's display number.
            // One O(n) pass — displayNumber(for:) rescans per call, and a
            // loop of it went quadratic.
            overlay.updateBadges(
                attr: attr,
                textView: textView,
                displayNumbers: Self.spanDisplayNumbers(in: context.coordinator.lastDoc),
                hiddenIDs: context.coordinator.lastHiddenAnnotationIDs
            )

            // Both restores need the chrome/geometry updateBadges just
            // produced. The clicked heading wins over the viewport anchor;
            // only one of the two is ever set.
            if update.foldChanged {
                context.coordinator.reanchorAfterFold()
                if let foldViewportAnchor = update.foldViewportAnchor {
                    context.coordinator.scrollToSourceOffset(foldViewportAnchor)
                }
            }
            context.coordinator.updateStickyHeader()

            // Async pass: catches layout that completes after this SwiftUI update
            // cycle. Task @MainActor keeps actor isolation so capturing the
            // non-Sendable views is fine (they're held by the view tree for the
            // task's ~1-frame lifetime). Read attr and doc from the coordinator AT
            // FIRE TIME, not from schedule-time captures: a reload can swap the
            // text storage in between, and unioning mark ranges from a stale attr
            // against the new layout places pills on text that moved.
            let coordinator = context.coordinator
            Task { @MainActor in
                guard let currentAttr = coordinator.currentAttr else { return }
                overlay.updateBadges(
                    attr: currentAttr,
                    textView: textView,
                    displayNumbers: Self.spanDisplayNumbers(in: coordinator.lastDoc),
                    // From the coordinator, like attr/doc — a schedule-time
                    // capture could pair the newest document with an older
                    // visibility filter when updates land back-to-back.
                    hiddenIDs: coordinator.lastHiddenAnnotationIDs
                )
                coordinator.updateStickyHeader()
            }
        } else if update.didUpdateAnnotationVisibility,
            let attr = context.coordinator.currentAttr
        {
            // Visibility does not move glyphs, so cached layout is already
            // authoritative. Only filter/recreate annotation pills; table
            // geometry is unchanged and need not be rescanned.
            overlay.updateBadges(
                attr: attr,
                textView: textView,
                displayNumbers: Self.spanDisplayNumbers(in: context.coordinator.lastDoc),
                hiddenIDs: context.coordinator.lastHiddenAnnotationIDs,
                updatesTableBorders: false
            )
        }

    }

}
extension MarkdownTextView {
    /// 1-based badge ordinals by document order among span annotations,
    /// matching the popover's display number.
    fileprivate static func spanDisplayNumbers(in doc: RenderedDocument?) -> [String: Int] {
        guard let doc else { return [:] }
        var numbers: [String: Int] = [:]
        var nextOrdinal = 1
        for annotation in doc.annotations where annotation.anchor == .span {
            numbers[annotation.id] = nextOrdinal
            nextOrdinal += 1
        }
        return numbers
    }
}
