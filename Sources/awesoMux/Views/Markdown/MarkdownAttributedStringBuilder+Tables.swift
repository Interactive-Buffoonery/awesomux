import AppKit
import AwesoMuxCore

extension MarkdownAttributedStringBuilder {
    // MARK: - Table layout (tab stops + grid attribute)

    /// Horizontal padding added on each side of a cell's content when computing
    /// column widths / tab stops. Also the inset the border pass strokes to.
    static let tableCellPadding: CGFloat = 10

    /// Vertical breathing room above and below each table row's text, applied
    /// as symmetric paragraph spacing. The border pass draws each horizontal
    /// rule this same distance past the row's glyphs, so the rule lands
    /// centered in the gap between rows (GUI smoke: text was nearly touching
    /// the rules).
    static let tableRowVerticalPadding: CGFloat = 5

    private struct CellRun {
        let range: NSRange
        let grid: TableCellGrid
    }

    /// Lays out Markdown tables with TextKit 2-compatible tab stops and stamps
    /// `.tableCellGrid` for the border/accessibility pass.
    static func applyTableLayout(_ result: NSMutableAttributedString, doc: RenderedDocument) {
        var cellRuns: [CellRun] = []
        // Accumulate per-cell width across inline runs before reducing to each
        // column's maximum width.
        struct CellKey: Hashable { let table: Int; let row: Int; let column: Int }
        var cellWidth: [CellKey: CGFloat] = [:]
        var columnAlign: [Int: [Int: TableColumnAlignment]] = [:]

        var location = 0
        for run in doc.runs {
            let length = (run.text as NSString).length
            let range = NSRange(location: location, length: length)
            location += length
            guard length > 0 else { continue }
            let grid: TableCellGrid
            let alignment: TableColumnAlignment
            switch run.style {
            case let .tableHeader(table, row, column, align):
                grid = TableCellGrid(table: table, row: row, column: column, isHeader: true)
                alignment = align
            case let .tableCell(table, row, column, align):
                grid = TableCellGrid(table: table, row: row, column: column, isHeader: false)
                alignment = align
            default: continue
            }
            let width = (run.text as NSString).size(withAttributes: [.font: font(for: run)]).width
            cellRuns.append(CellRun(range: range, grid: grid))
            cellWidth[CellKey(table: grid.table, row: grid.row, column: grid.column), default: 0] += width
            columnAlign[grid.table, default: [:]][grid.column] = alignment
        }
        guard !cellRuns.isEmpty else { return }

        // Wide tables still wrap at the pane edge because each row is one
        // paragraph; `CommentBadgeOverlay` suppresses borders for wrapped cells.
        var columnWidths: [Int: [Int: CGFloat]] = [:]
        for (key, width) in cellWidth {
            columnWidths[key.table, default: [:]][key.column] =
                max(columnWidths[key.table]?[key.column] ?? 0, width)
        }

        let tableStyle = tableStyles(columnWidths: columnWidths, columnAlign: columnAlign)
        applyCellStyles(to: result, cellRuns: cellRuns, tableStyle: tableStyle)
    }

    private static func tableStyles(
        columnWidths: [Int: [Int: CGFloat]], columnAlign: [Int: [Int: TableColumnAlignment]]
    ) -> [Int: NSParagraphStyle] {
        // NSTextTab positions the text after the tab; store each column's start
        // x-position so the next stop lands past the previous column's max width.
        let gutter = tableCellPadding * 2
        var columnStart: [Int: [CGFloat]] = [:]
        for (table, widths) in columnWidths {
            let columnCount = (widths.keys.max() ?? 0) + 1
            var starts: [CGFloat] = []
            var position: CGFloat = tableCellPadding
            for column in 0..<columnCount {
                starts.append(position)
                position += (widths[column] ?? 0) + gutter
            }
            columnStart[table] = starts
        }

        var tableStyle: [Int: NSParagraphStyle] = [:]
        for (table, starts) in columnStart {
            guard let widths = columnWidths[table] else { continue }
            let paragraph = NSMutableParagraphStyle()
            // Column 0 starts at the head indent; later columns use tab stops
            // placed at the left edge, right edge, or center by GFM alignment.
            paragraph.tabStops = starts.enumerated().dropFirst().map { idx, start in
                let align = columnAlign[table]?[idx] ?? .left
                let width = widths[idx] ?? 0
                let location: CGFloat
                switch align {
                case .left: location = start
                case .right: location = start + width
                case .center: location = start + width / 2
                }
                return NSTextTab(textAlignment: nsAlignment(align), location: location, options: [:])
            }
            paragraph.firstLineHeadIndent = starts.first ?? tableCellPadding
            paragraph.headIndent = starts.first ?? tableCellPadding
            // Symmetric row padding; the grid pass mirrors this as its rule
            // offset so rules bisect the row gaps.
            paragraph.paragraphSpacingBefore = tableRowVerticalPadding
            paragraph.paragraphSpacing = tableRowVerticalPadding
            // Column 0 has no leading tab, so it stays left-aligned.
            tableStyle[table] = paragraph
        }
        return tableStyle
    }

    private static func applyCellStyles(
        to result: NSMutableAttributedString, cellRuns: [CellRun], tableStyle: [Int: NSParagraphStyle]
    ) {
        // Apply the paragraph style to the full row, including rows whose first
        // character is a synthetic separator or list marker. Cell runs arrive
        // in storage order, so defer the style write until we leave a paragraph.
        let sourceText = result.string as NSString
        var pending: (range: NSRange, style: NSParagraphStyle)?
        for cell in cellRuns {
            result.addAttribute(.tableCellGrid, value: cell.grid, range: cell.range)
            guard let style = tableStyle[cell.grid.table] else { continue }
            var location = cell.range.location
            while location < NSMaxRange(cell.range) {
                let paragraph: NSRange
                if let current = pending, NSLocationInRange(location, current.range) {
                    paragraph = current.range
                } else {
                    if let current = pending {
                        result.addAttribute(.paragraphStyle, value: current.style, range: current.range)
                    }
                    paragraph = sourceText.paragraphRange(for: NSRange(location: location, length: 0))
                }
                pending = (paragraph, style)
                location = NSMaxRange(paragraph)
            }
        }
        if let pending {
            result.addAttribute(.paragraphStyle, value: pending.style, range: pending.range)
        }
    }

    private static func nsAlignment(_ alignment: TableColumnAlignment) -> NSTextAlignment {
        switch alignment {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }
}
