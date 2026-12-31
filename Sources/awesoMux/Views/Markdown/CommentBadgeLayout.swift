import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension CommentBadgeOverlay {
    // MARK: - Badge update

    /// Recompute pill positions from the text layout manager.
    ///
    /// Each pill is anchored at the **trailing edge of the mark's last glyph**, not
    /// the line fragment's trailing edge. For a mark in the middle
    /// of a paragraph the pill sits immediately after the highlighted text regardless
    /// of line length; for a mark that wraps, the pill appears after the last glyph
    /// on the mark's final wrapped line.
    ///
    /// All resulting pill rects are in **this overlay's coordinate space, which is
    /// identical to the text view's flipped space** (the overlay is a bounds-sized
    /// subview of the text view and overrides `isFlipped`). The mark's last-glyph
    /// rect comes from `glyphTrailingRectInTextView`, which converts
    /// `firstRect(forCharacterRange:)` (screen) → window → text-view space.
    func updateBadges(
        attr: NSAttributedString,
        textView: NSTextView,
        displayNumbers: [String: Int] = [:],
        hiddenIDs: Set<String> = [],
        updatesTableBorders: Bool = true
    ) {
        guard textView.textLayoutManager != nil,
            textView.textContentStorage != nil,
            textView.textContainer != nil
        else {
            // Remove all non-add pills but keep any existing add pill.
            pills = pills.filter { $0.markID == nil }
            // This is the only path that skips updateTableBorders — clear the
            // table state too, or the cached AX elements keep announcing the
            // previous layout's cells.
            tableBorderRects = []
            tableCellInfos = []
            tableAXFrames = [:]
            builtTableElements = nil
            tableStructureSignature = []
            clearSectionChrome()
            needsDisplay = true
            return
        }

        let markRangeByID = markRanges(in: attr)

        var newPills: [Pill] = []

        for (markID, fullRange) in markRangeByID {
            guard fullRange.length > 0, !hiddenIDs.contains(markID) else { continue }

            // Glyph-level trailing edge of the mark's last character, in text-view
            // (== overlay) space. firstRect respects ligatures/RTL/composite glyphs;
            // for a wrapped mark it returns the final glyph's line fragment.
            guard
                let tvRect = Self.glyphTrailingRectInTextView(
                    lastCharOf: fullRange, in: textView
                )
            else { continue }

            newPills.append(
                Pill(
                    markID: markID,
                    displayNumber: displayNumbers[markID],
                    rect: Self.pillRect(afterTrailingRect: tvRect)
                ))
        }

        newPills.sort { $0.rect.minY < $1.rect.minY }

        // Preserve the existing add pill (nil markID); it is managed by updateAddPill.
        let addPill = pills.first(where: { $0.markID == nil })
        pills = newPills + (addPill.map { [$0] } ?? [])

        // Cache inputs so layout() can recompute pill geometry on a resize
        // reflow; cleared when the document has no marks (fast path).
        if markRangeByID.isEmpty {
            badgeAttr = nil
            badgeTextView = nil
            badgeDisplayNumbers = [:]
            badgeHiddenIDs = []
        } else {
            badgeAttr = attr
            badgeTextView = textView
            badgeDisplayNumbers = displayNumbers
            badgeHiddenIDs = hiddenIDs
        }

        if updatesTableBorders {
            updateTableBorders(attr: attr, textView: textView)
        }
        updateSectionChrome(attr: attr, textView: textView)
        needsDisplay = true
    }

    private func markRanges(in attr: NSAttributedString) -> [String: NSRange] {

        // Collect the full NSRange for each markID by unioning all attribute runs.
        // A multi-run mark (e.g. bold + mark on the same span) produces several runs
        // with the same markID; we need the span's overall last character.
        var markRangeByID: [String: NSRange] = [:]
        attr.enumerateAttribute(
            .markID,
            in: NSRange(location: 0, length: attr.length),
            options: []
        ) { value, nsRange, _ in
            guard let markID = value as? String else { return }
            if let existing = markRangeByID[markID] {
                let newLoc = min(existing.location, nsRange.location)
                let newMax = max(NSMaxRange(existing), NSMaxRange(nsRange))
                markRangeByID[markID] = NSRange(location: newLoc, length: newMax - newLoc)
            } else {
                markRangeByID[markID] = nsRange
            }
        }

        return markRangeByID
    }
    func sectionKeyRanges(in attr: NSAttributedString) -> [(key: String, range: NSRange)] {
        if let sectionRangeAttr, sectionRangeAttr === attr { return sectionRanges }
        sectionKeyEnumerationCountForTesting += 1
        var out: [(key: String, range: NSRange)] = []
        attr.enumerateAttribute(
            .diffSectionKey,
            in: NSRange(location: 0, length: attr.length),
            options: []
        ) { value, nsRange, _ in
            guard let key = value as? String, nsRange.length > 0 else { return }
            out.append((key, nsRange))
        }
        sectionRangeAttr = attr
        sectionRanges = out
        return out
    }

    /// Resolve one chrome entry per branch-changes file heading. Cheap enough to
    /// run on every layout pass because the heading ranges come from the
    /// per-string cache above: this resolves one rect per heading and touches no
    /// diff line (see the row-wash note on `diffRows` for why those stay
    /// draw-time only).
    func updateSectionChrome(attr: NSAttributedString, textView: NSTextView) {
        let previous = sectionChrome

        let out = sectionLayout(attr: attr, textView: textView)
        sectionChrome = out
        sectionAttr = out.isEmpty ? nil : attr
        sectionTextView = out.isEmpty ? nil : textView
        if out.isEmpty {
            // Alongside sectionAttr: navigating a pane from a large diff to a
            // plain document would otherwise keep the diff's attributed string
            // alive here for the pane's lifetime.
            sectionRangeAttr = nil
            sectionRanges = []
        }
        let signature = out.map { chrome -> Int in
            var hasher = Hasher()
            hasher.combine(chrome.key)
            hasher.combine(chrome.title)
            hasher.combine(chrome.added)
            hasher.combine(chrome.removed)
            hasher.combine(chrome.foldable)
            return hasher.finalize()
        }
        let structureChanged = signature != sectionStructureSignature
        if structureChanged {
            sectionStructureSignature = signature
            builtSectionElements = nil
        }
        guard out != previous else { return }
        window?.invalidateCursorRects(for: self)
        // A fold changes each button's value; the held elements resolve that
        // live, but an assistive client only re-reads when told to.
        // Deliberately NOT posted for a pure geometry move: `out != previous`
        // also fires on every layout frame of a pane drag, and announcing each
        // one turns a drag into a notification stream with VoiceOver on. That
        // makes the trigger narrower than the AXTable path's, which posts on its
        // structure signature alone — collapsed state is state the table has no
        // equivalent of. Positional compare is sound because a structure change
        // (which includes key order) is already covered by the first clause.
        if window != nil,
            structureChanged || out.map(\.collapsed) != previous.map(\.collapsed)
        {
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
        onSectionChromeChanged?()
    }

    private func sectionLayout(attr: NSAttributedString, textView: NSTextView) -> [SectionChrome] {
        var out: [SectionChrome] = []
        if let counts = sectionCounts {
            let width = bounds.width
            let titles = sectionTitles
            let collapsed = collapsedSections
            let foldable = foldableKeys
            for (key, nsRange) in sectionKeyRanges(in: attr) {
                guard let cell = Self.cellRectInTextView(range: nsRange, in: textView) else {
                    continue
                }
                // enumerateAttribute reports the widest effective range for the
                // key, so one heading is normally one range; merging keeps the
                // union correct if a run ever splits.
                if let last = out.last, last.key == key {
                    out[out.count - 1] = SectionChrome(
                        key: key, title: last.title,
                        headingRect: last.headingRect.union(cell.rect), rowRect: last.rowRect,
                        collapsed: last.collapsed, added: last.added, removed: last.removed,
                        foldable: last.foldable)
                    continue
                }
                let count = counts[key] ?? (added: 0, removed: 0)
                out.append(
                    SectionChrome(
                        key: key,
                        title: titles[key] ?? key,
                        headingRect: cell.rect,
                        rowRect: NSRect(
                            x: 0, y: cell.rect.minY, width: width, height: cell.rect.height),
                        collapsed: collapsed.contains(key),
                        added: count.added,
                        removed: count.removed,
                        foldable: foldable.contains(key)))
            }
        }

        return out
    }
    private func clearSectionChrome() {
        sectionAttr = nil
        sectionTextView = nil
        sectionRangeAttr = nil
        sectionRanges = []
        builtSectionElements = nil
        sectionStructureSignature = []
        guard !sectionChrome.isEmpty else { return }
        sectionChrome = []
        window?.invalidateCursorRects(for: self)
        if window != nil {
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
        onSectionChromeChanged?()
    }

}
