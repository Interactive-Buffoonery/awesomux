import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension CommentBadgeOverlay {
    private func tableCellRanges(
        in attr: NSAttributedString
    ) -> [TableCellRange] {
        if let tableRangeAttr, tableRangeAttr === attr { return tableRanges }
        var out: [TableCellRange] = []
        let full = attr.string as NSString
        attr.enumerateAttribute(
            .tableCellGrid,
            in: NSRange(location: 0, length: attr.length),
            options: []
        ) { value, nsRange, _ in
            guard let grid = value as? TableCellGrid, nsRange.length > 0 else { return }
            out.append(TableCellRange(grid: grid, range: nsRange, text: full.substring(with: nsRange)))
        }
        tableRangeAttr = attr
        tableRanges = out
        return out
    }

    func updateTableBorders(attr: NSAttributedString, textView: NSTextView) {
        // Collect each cell's text rect tagged with its grid position.
        var cells: [(grid: TableCellGrid, rect: NSRect)] = []
        var infos: [TableCellInfo] = []
        var wrappedTables: Set<Int> = []
        for entry in tableCellRanges(in: attr) {
            guard let cell = Self.cellRectInTextView(range: entry.range, in: textView) else {
                continue
            }
            if cell.segments > 1 {
                wrappedTables.insert(entry.grid.table)
            }
            cells.append((entry.grid, cell.rect))
            infos.append(TableCellInfo(grid: entry.grid, rect: cell.rect, text: entry.text))
        }
        // Cache inputs so a plain relayout (resize) can refresh borders via layout();
        // clear them when there are no tables so table-free documents keep the nil
        // fast-path in layout() instead of re-enumerating on every resize frame.
        if cells.isEmpty {
            borderAttr = nil
            borderTextView = nil
        } else {
            borderAttr = attr
            borderTextView = textView
        }
        // segments > 1 suppression: the container is infinite and
        // table rows cannot wrap, so this is a retained safety net (e.g. a
        // TextKit fallback path).
        tableBorderRects = Self.gridLines(for: cells.filter { !wrappedTables.contains($0.grid.table) })
        tableCellInfos = infos

        // AXTable upkeep: frames refresh on every pass (built elements
        // look their rects up live), but the element tree is only INVALIDATED
        // when the table STRUCTURE changes — VoiceOver holds element references
        // while navigating, and churning identities per reflow would drop its
        // cursor. Structural changes are announced so a running client re-reads,
        // and that re-read is what rebuilds the tree.
        let grids = Self.tableAXGrids(from: infos)
        tableAXFrames = Self.tableAXFrames(for: grids)
        let signature = grids.map { grid -> Int in
            var hasher = Hasher()
            hasher.combine(grid.table)
            hasher.combine(grid.rowCount)
            hasher.combine(grid.columnCount)
            for row in grid.cells {
                for cell in row {
                    hasher.combine(cell?.text)
                    hasher.combine(cell?.grid.isHeader)
                }
            }
            return hasher.finalize()
        }
        if signature != tableStructureSignature {
            tableStructureSignature = signature
            builtTableElements = nil
            if window != nil {
                NSAccessibility.post(element: self, notification: .layoutChanged)
            }
        }
    }

    /// Full-width row washes for the diff lines whose layout fragments
    /// intersect `rect` (overlay space), one rect per run of same-colored
    /// consecutive lines so a block of additions is one wash with no hairline
    /// seams where rounding leaves a fraction of a point between rows.
    ///
    /// Computed at draw time for the visible rows only, never cached: a diff at
    /// the renderer's budget has tens of thousands of tinted lines, and resolving
    /// each one's geometry on every relayout — the way table borders are — would
    /// force full-document layout on every frame of a pane drag. Each diff line
    /// is its own paragraph, so its layout fragment starts at the line's first
    /// character, which is where the tint attribute is read.
    /// Collect row washes and hunk rules in one walk of the visible fragments.
    static func diffRows(
        intersecting rect: NSRect, in textView: NSTextView, width: CGFloat
    ) -> (tints: [(rect: NSRect, color: NSColor)], rules: [NSRect]) {
        guard let layoutManager = textView.textLayoutManager,
            let contentStorage = textView.textContentStorage,
            let storage = textView.textStorage
        else { return ([], []) }
        let inset = textView.textContainerInset
        // Fragment frames are in container space; `rect` arrives in overlay
        // (== text view) space, which is the container offset by the inset.
        let containerRect = rect.offsetBy(dx: -inset.width, dy: -inset.height)
        guard
            let first = layoutManager.textLayoutFragment(
                for: CGPoint(x: 0, y: max(0, containerRect.minY)))
        else { return ([], []) }
        let documentStart = contentStorage.documentRange.location
        var tints: [(rect: NSRect, color: NSColor)] = []
        var rules: [NSRect] = []
        layoutManager.enumerateTextLayoutFragments(
            from: first.rangeInElement.location, options: [.ensuresLayout]
        ) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.minY > containerRect.maxY { return false }
            let offset = contentStorage.offset(from: documentStart, to: fragment.rangeInElement.location)
            guard offset >= 0, offset < storage.length else { return true }
            let rowY = frame.minY + inset.height
            if let color = storage.attribute(.diffLineTint, at: offset, effectiveRange: nil) as? NSColor {
                let row = NSRect(x: 0, y: rowY, width: width, height: frame.height)
                // One rect per run of same-colored consecutive lines, so a block
                // of additions is one wash with no hairline seams where rounding
                // leaves a fraction of a point between rows.
                if let last = tints.last, last.color == color, abs(last.rect.maxY - row.minY) < 1 {
                    tints[tints.count - 1].rect = last.rect.union(row)
                } else {
                    tints.append((row, color))
                }
            }
            if storage.attribute(.diffHunkRule, at: offset, effectiveRange: nil) != nil {
                rules.append(NSRect(x: 0, y: rowY, width: width, height: 1))
            }
            return true
        }
        return (tints, rules)
    }

    /// Build a clean grid (outer frame + interior column/row rules) from the raw
    /// per-cell text rects. Drawing a padded box per cell looks ragged: cells in a
    /// column have different text widths and the boxes overlap/gap. Instead we snap
    /// to a shared grid — per-column x-boundaries and per-row y-boundaries unioned
    /// across the whole table — and emit thin rects for each rule so `draw` can
    /// stroke them uniformly. One grid per table serial.
    static func gridLines(for cells: [(grid: TableCellGrid, rect: NSRect)]) -> [NSRect] {
        let pad = MarkdownAttributedStringBuilder.tableCellPadding
        var out: [NSRect] = []

        let byTable = Dictionary(grouping: cells, by: { $0.grid.table })
        for (_, tableCells) in byTable {
            guard !tableCells.isEmpty else { continue }

            let columns = (tableCells.map { $0.grid.column }.max() ?? 0) + 1
            let rows = (tableCells.map { $0.grid.row }.max() ?? 0) + 1

            // Per-column right edge and per-row top/bottom, seeded to sentinels so an
            // empty cell (which emits no run → no rect) leaves its column/row
            // UNPOPULATED rather than pinned to 0 or infinity. GFM allows empty cells,
            // empty columns, and ragged rows; deriving boundaries only from populated
            // cells and carrying the last-seen edge across gaps keeps the grid monotonic
            // instead of drawing a rule at 0 or ±greatestFiniteMagnitude.
            var columnMaxX = [CGFloat](repeating: -.greatestFiniteMagnitude, count: columns)
            var rowMinY = [CGFloat](repeating: .greatestFiniteMagnitude, count: rows)
            var rowMaxY = [CGFloat](repeating: -.greatestFiniteMagnitude, count: rows)
            var tableMinX = CGFloat.greatestFiniteMagnitude
            for cell in tableCells {
                columnMaxX[cell.grid.column] = max(columnMaxX[cell.grid.column], cell.rect.maxX)
                tableMinX = min(tableMinX, cell.rect.minX)
                rowMinY[cell.grid.row] = min(rowMinY[cell.grid.row], cell.rect.minY)
                rowMaxY[cell.grid.row] = max(rowMaxY[cell.grid.row], cell.rect.maxY)
            }
            guard tableMinX.isFinite else { continue }

            // x-boundaries: left frame, then each column's right edge (padded). An empty
            // column (never populated → still sentinel) inherits the previous boundary so
            // the grid stays monotonic and draws no zero-width column.
            // Matches the rows' paragraph spacing so each rule sits centered
            // between the row texts instead of hugging the glyphs.
            let vpad = MarkdownAttributedStringBuilder.tableRowVerticalPadding
            var columnEdges: [CGFloat] = [tableMinX - pad]
            for column in 0..<columns {
                let edge = columnMaxX[column].isFinite ? columnMaxX[column] + pad : columnEdges.last!
                columnEdges.append(max(edge, columnEdges.last!))
            }
            // y-boundaries: table top (first populated row's minY), then each row's
            // bottom. Empty rows inherit the previous bottom. Skip the whole table if no
            // row was populated (nothing to anchor the top edge to).
            guard let tableTop = rowMinY.filter({ $0.isFinite }).min() else { continue }
            var rowEdges: [CGFloat] = [tableTop - vpad]
            for row in 0..<rows {
                let edge = rowMaxY[row].isFinite ? rowMaxY[row] + vpad : rowEdges.last!
                rowEdges.append(max(edge, rowEdges.last!))
            }

            guard let left = columnEdges.first, let right = columnEdges.last,
                let top = rowEdges.first, let bottom = rowEdges.last
            else { continue }
            let line: CGFloat = 1

            // Vertical rules (including outer left/right).
            for columnX in columnEdges {
                out.append(NSRect(x: columnX - line / 2, y: top, width: line, height: bottom - top))
            }
            // Horizontal rules (including outer top/bottom).
            for rowY in rowEdges {
                out.append(NSRect(x: left, y: rowY - line / 2, width: right - left, height: line))
            }
        }
        return out
    }

    /// Bounding rect of `range` in text-view (flipped) space plus the number of
    /// layout segments it spanned, or nil if layout is unavailable. `segments > 1`
    /// means the range wrapped across line fragments — callers use it to detect
    /// tables too wide for the pane.
    ///
    /// Uses TextKit 2 segment geometry (`enumerateTextSegments`), NOT
    /// `firstRect(forCharacterRange:)`. `firstRect` returns a SCREEN rect and needs
    /// the window materialized + layout settled; on a cold open it returns `.zero`,
    /// which made the borders flaky across launches. `enumerateTextSegments` yields
    /// frames already in container space with no window dependency — the same
    /// reliable path `MarkdownTextView.scrollAnchorSourceOffset` uses. Container
    /// space → text-view space is a translation by the container origin (the
    /// text container inset). Per ADR 0018 the grid is drawn from fragment geometry.
    static func cellRectInTextView(range: NSRange, in textView: NSTextView) -> (rect: NSRect, segments: Int)? {
        guard range.length > 0,
            let layoutManager = textView.textLayoutManager,
            let contentStorage = textView.textContentStorage,
            let start = contentStorage.location(
                contentStorage.documentRange.location, offsetBy: range.location),
            let end = contentStorage.location(start, offsetBy: range.length),
            let textRange = NSTextRange(location: start, end: end)
        else { return nil }

        let inset = textView.textContainerInset
        var union: NSRect?
        // "Segments" = DISTINCT line-fragment Y origins, not raw callbacks:
        // enumerateTextSegments can emit duplicate callbacks with identical
        // frames for one visual segment (observed with tab-stop table rows
        // under an unbounded container), and a raw count would falsely report
        // a single-line cell as wrapped.
        var lineYs: Set<CGFloat> = []
        layoutManager.enumerateTextSegments(
            in: textRange, type: .standard, options: []
        ) { _, segmentFrame, _, _ in
            let framed = segmentFrame.offsetBy(dx: inset.width, dy: inset.height)
            union = union.map { $0.union(framed) } ?? framed
            lineYs.insert(framed.minY.rounded())
            return true
        }
        return union.map { ($0, lineYs.count) }
    }

    /// Add or remove the "add" pill at the trailing edge of the current selection.
    /// `trailingRect` is the last selected glyph's rect in overlay (text-view) space.
    /// Pass `nil` to remove the add pill.

}
