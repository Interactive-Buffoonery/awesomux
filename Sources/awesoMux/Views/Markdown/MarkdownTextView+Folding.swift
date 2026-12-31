import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

extension MarkdownTextView {
    // MARK: - Folding

    /// The document with every collapsed section's body removed. The index was
    /// built on the unfolded document, and its run ranges address that
    /// document, which is the one this always folds from.
    ///
    /// `nonisolated`: MarkdownTextView is @MainActor and the test suite is not.
    nonisolated static func foldedDocument(
        _ doc: RenderedDocument, index: BranchDiffSectionIndex?, collapsed: Set<String>
    ) -> RenderedDocument {
        guard let index, !collapsed.isEmpty else { return doc }
        let ranges = index.sections.filter { collapsed.contains($0.key) && $0.isFoldable }.map(\.bodyRuns)
        return doc.folding(removingRunRanges: ranges)
    }

    struct FoldTextEdit: Equatable {
        let currentRange: NSRange
        let replacementRange: NSRange
    }

    /// The character edit for one heading toggle. Ranges are UTF-16, matching
    /// `NSAttributedString`. Multi-section changes return nil so Collapse All
    /// and Expand All keep the faster whole-document replacement path.
    nonisolated static func foldTextEdit(
        in doc: RenderedDocument,
        index: BranchDiffSectionIndex,
        from oldCollapsed: Set<String>,
        to newCollapsed: Set<String>
    ) -> FoldTextEdit? {
        var runOffsets = [Int](repeating: 0, count: doc.runs.count + 1)
        for runIndex in doc.runs.indices {
            runOffsets[runIndex + 1] =
                runOffsets[runIndex] + (doc.runs[runIndex].text as NSString).length
        }

        var oldRemovedBefore = 0
        var newRemovedBefore = 0
        var edit: FoldTextEdit?
        for section in index.sections where section.isFoldable {
            guard section.bodyRuns.lowerBound >= 0,
                section.bodyRuns.upperBound <= doc.runs.count
            else { return nil }
            let bodyStart = runOffsets[section.bodyRuns.lowerBound]
            let bodyLength =
                runOffsets[section.bodyRuns.upperBound] - bodyStart
            let wasCollapsed = oldCollapsed.contains(section.key)
            let isCollapsed = newCollapsed.contains(section.key)
            if wasCollapsed != isCollapsed {
                guard edit == nil else { return nil }
                edit = FoldTextEdit(
                    currentRange: NSRange(
                        location: bodyStart - oldRemovedBefore,
                        length: wasCollapsed ? 0 : bodyLength
                    ),
                    replacementRange: NSRange(
                        location: bodyStart - newRemovedBefore,
                        length: isCollapsed ? 0 : bodyLength
                    )
                )
            }
            if wasCollapsed { oldRemovedBefore += bodyLength }
            if isCollapsed { newRemovedBefore += bodyLength }
        }
        return edit
    }

    /// Where a selection — or a bare caret — lands after a fold.
    ///
    /// Pure UTF-16 arithmetic over `doc`'s runs. A fold removes whole runs and
    /// moves nothing else, so a boundary in surviving text shifts by the total
    /// length removed before it; an unfold shifts it forward by what was
    /// re-inserted. A selection that overlaps text this pass hides collapses to
    /// a caret at the fold point — AppKit keeps the stale indices otherwise,
    /// which after a fold highlight unrelated text further down.
    ///
    /// `collapsedSections.from` and `collapsedSections.to` are both applied to the SAME unfolded
    /// `doc`, so one call covers a fold, an unfold, and a Collapse All that does
    /// both at once. Only valid while `doc` and `index` are unchanged across the
    /// pass. The caller checks this first. Mapping through source spans loses
    /// multiline selections inside diff fences because their source lines are
    /// discontiguous. Keeping UTF-16 ranges also avoids resetting carets to zero.
    nonisolated static func preservedSelectionRange(
        _ selection: NSRange,
        in doc: RenderedDocument,
        index: BranchDiffSectionIndex?,
        collapsedSections: (from: Set<String>, to: Set<String>),
        replacementLength: Int
    ) -> NSRange {
        let wasHidden = hiddenRuns(collapsedSections.from, index: index)
        let isHidden = hiddenRuns(collapsedSections.to, index: index)
        let selectionEnd = selection.location + selection.length

        var oldOffset = 0  // walks the string the selection was taken from
        var newOffset = 0  // walks the string that replaces it
        var lower: Int?
        var upper: Int?
        /// Where the selection first met text this pass removes. Non-nil means
        /// the selection cannot survive as a range.
        var collapsePoint: Int?
        /// Old-string start of the first run this pass removes, so a selection
        /// that resolved nothing can be placed on the correct side of the fold.
        var firstRemovedStart: Int?

        for (runIndex, run) in doc.runs.enumerated() {
            let length = (run.text as NSString).length
            let inOld = !wasHidden.contains(runIndex)
            let inNew = !isHidden.contains(runIndex)
            guard inOld else {
                // Absent from the old string; an unfold puts it back, which
                // pushes everything after it forward in the new one.
                if inNew { newOffset += length }
                continue
            }
            let start = oldOffset
            let end = oldOffset + length
            oldOffset = end
            guard inNew else {
                firstRemovedStart = firstRemovedStart ?? start
                // Half-open on both sides: a boundary sitting exactly on the
                // edge of a removed run belongs to its surviving neighbour.
                if collapsePoint == nil, selection.location < end, selectionEnd > start {
                    collapsePoint = newOffset
                }
                continue
            }
            if lower == nil, selection.location >= start, selection.location <= end {
                lower = newOffset + (selection.location - start)
            }
            if upper == nil, selectionEnd >= start, selectionEnd <= end {
                upper = newOffset + (selectionEnd - start)
            }
            newOffset += length
        }

        if let collapsePoint {
            return NSRange(location: min(max(0, collapsePoint), replacementLength), length: 0)
        }
        guard let lower, let upper, lower <= upper, upper <= replacementLength else {
            // Nothing resolved, so the selection lay past the last surviving
            // run — normally because the document's LAST run is the one folded.
            // Which end it collapses to depends on which side of the fold it
            // started: everything removed sat after it, or before it.
            if let firstRemovedStart, selection.location < firstRemovedStart {
                return NSRange(location: 0, length: 0)
            }
            return NSRange(location: min(max(0, newOffset), replacementLength), length: 0)
        }
        return NSRange(location: lower, length: upper - lower)
    }

    nonisolated private static func hiddenRuns(_ collapsed: Set<String>, index: BranchDiffSectionIndex?) -> Set<Int> {
        guard let index, !collapsed.isEmpty else { return [] }
        var out: Set<Int> = []
        for section in index.sections
        where collapsed.contains(section.key) && section.isFoldable {
            out.formUnion(section.bodyRuns)
        }
        return out
    }

}
