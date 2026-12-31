import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension CommentBadgeOverlay {
    // MARK: - AXTable tree

    /// Identity of one node in a table's accessibility tree, used to look up its
    /// CURRENT rect in `tableAXFrames` at query time. Elements are cached across
    /// layout passes (VoiceOver holds references while the user navigates), so
    /// their frames must be looked up live, never captured — a resize reflow
    /// would otherwise leave every held element announcing stale geometry.
    enum TableAXNode: Hashable {
        case table(Int)
        case row(table: Int, row: Int)
        case column(table: Int, column: Int)
        case cell(table: Int, row: Int, column: Int)
    }

    /// A logical table cell coalesced from its attributed runs — a cell with
    /// inline styling ("**bold** text") spans several runs sharing one
    /// (table, row, column). Rect is the union; text concatenates in document
    /// order (the attribute enumeration walks the string front to back).
    struct LogicalTableCell {
        let grid: TableCellGrid
        let rect: NSRect
        let text: String
    }

    /// One table's rectangularized grid. `cells[row][column]` is nil where GFM
    /// omitted the cell (empty cell, ragged row) — the exposed AXTable must stay
    /// rectangular so VoiceOver's row/column position math never lands in a hole.
    struct TableAXGrid {
        let table: Int
        let rowCount: Int
        let columnCount: Int
        let cells: [[LogicalTableCell?]]
    }

    /// Hard ceiling on rows × columns per table for AXTable exposure. The grid
    /// is a DENSE allocation sized by MAX indices, and this pass runs on every
    /// overlay layout — a crafted document could otherwise claim enormous
    /// indices from tiny input and hang the main thread during resize. Past
    /// the cap a table keeps its drawn borders but exposes no AXTable.
    static let axTableCellCap = 5_000

    /// Test hook: the AXTable tree, materializing it the way an accessibility
    /// query would (headless tests have no window, so `accessibilityChildren()`
    /// is unreachable to them).
    var tableAccessibilityElements: [NSAccessibilityElement] { materializedTableElements() }

    /// Coalesce per-run cell infos into rectangular logical grids, ordered by
    /// table serial. Pure — unit-testable without a view tree.
    static func tableAXGrids(from infos: [TableCellInfo]) -> [TableAXGrid] {
        struct Key: Hashable {
            let table: Int
            let row: Int
            let column: Int
        }
        var merged: [Key: LogicalTableCell] = [:]
        for info in infos {
            let key = Key(table: info.grid.table, row: info.grid.row, column: info.grid.column)
            if let existing = merged[key] {
                merged[key] = LogicalTableCell(
                    grid: existing.grid,
                    rect: existing.rect.union(info.rect),
                    text: existing.text + info.text
                )
            } else {
                merged[key] = LogicalTableCell(grid: info.grid, rect: info.rect, text: info.text)
            }
        }
        let byTable = Dictionary(grouping: merged.values, by: { $0.grid.table })
        return byTable.keys.sorted().compactMap { table in
            guard let cells = byTable[table], !cells.isEmpty else { return nil }
            let rowCount = (cells.map { $0.grid.row }.max() ?? 0) + 1
            let columnCount = (cells.map { $0.grid.column }.max() ?? 0) + 1
            guard rowCount * columnCount <= Self.axTableCellCap else { return nil }
            var grid = [[LogicalTableCell?]](
                repeating: [LogicalTableCell?](repeating: nil, count: columnCount),
                count: rowCount
            )
            for cell in cells {
                grid[cell.grid.row][cell.grid.column] = cell
            }
            return TableAXGrid(
                table: table, rowCount: rowCount, columnCount: columnCount, cells: grid)
        }
    }

    /// Live-lookup frames for every AX node. Placeholder cells (grid holes) get
    /// the intersection of their row's Y-extent and column's X-extent when both
    /// are known from populated neighbors; otherwise no frame at all — inventing
    /// geometry (e.g. the whole table rect) would give VoiceOver overlapping,
    /// spatially incoherent cells.
    static func tableAXFrames(for grids: [TableAXGrid]) -> [TableAXNode: NSRect] {
        var frames: [TableAXNode: NSRect] = [:]
        for grid in grids {
            var rowRects = [NSRect?](repeating: nil, count: grid.rowCount)
            var columnRects = [NSRect?](repeating: nil, count: grid.columnCount)
            var tableRect: NSRect?
            for row in 0..<grid.rowCount {
                for column in 0..<grid.columnCount {
                    guard let cell = grid.cells[row][column] else { continue }
                    rowRects[row] = rowRects[row].map { $0.union(cell.rect) } ?? cell.rect
                    columnRects[column] = columnRects[column].map { $0.union(cell.rect) } ?? cell.rect
                    tableRect = tableRect.map { $0.union(cell.rect) } ?? cell.rect
                }
            }
            // tableAXGrids only emits tables with ≥1 populated cell, so the
            // table rect always resolves.
            guard let tableRect else { continue }
            frames[.table(grid.table)] = tableRect

            interpolateEmptyAxes(grid, tableRect: tableRect, rowRects: &rowRects, columnRects: &columnRects)
            recordFrames(grid, rowRects: rowRects, columnRects: columnRects, frames: &frames)
        }
        return frames
    }

    /// Build the table/row/column/cell element tree on first query since the last
    /// structural change, then hold it — VoiceOver keeps references to these
    /// elements while the user navigates, so re-entrant queries must hand back the
    /// same identities. Grids are recomputed from `tableCellInfos` rather than
    /// stashed: the infos are retained anyway, and a coalesced copy of every cell's
    /// text is exactly the kind of retention this deferral exists to avoid.
    func materializedTableElements() -> [TableCellAccessibilityElement] {
        if let builtTableElements { return builtTableElements }
        let elements = makeTableAccessibilityElements(
            grids: Self.tableAXGrids(from: tableCellInfos))
        builtTableElements = elements
        return elements
    }

    /// Frames are deliberately absent here — they stay live through
    /// `tableAXFrames` lookups, which is what lets a tree built long after the
    /// render still announce current geometry.
    private func makeTableAccessibilityElements(
        grids: [TableAXGrid]
    ) -> [TableCellAccessibilityElement] {
        grids.map { grid in
            let tableElement = liveFrameElement(role: .table, node: .table(grid.table))
            tableElement.setAccessibilityParent(self)

            let headerText = columnHeaders(in: grid)
            var rowElements: [TableCellAccessibilityElement] = []
            var headerCellElements: [TableCellAccessibilityElement] = []
            var cellsByColumn = [[TableCellAccessibilityElement]](
                repeating: [], count: grid.columnCount)
            for row in 0..<grid.rowCount {
                let rowElement = liveFrameElement(
                    role: .row, node: .row(table: grid.table, row: row))
                rowElement.setAccessibilityParent(tableElement)
                rowElement.setAccessibilityIndex(row)
                var cellElements: [TableCellAccessibilityElement] = []
                for column in 0..<grid.columnCount {
                    let cellElement = liveFrameElement(
                        role: .cell, node: .cell(table: grid.table, row: row, column: column))
                    cellElement.setAccessibilityParent(rowElement)
                    cellElement.setAccessibilityRowIndexRange(NSRange(location: row, length: 1))
                    cellElement.setAccessibilityColumnIndexRange(NSRange(location: column, length: 1))
                    let cell = grid.cells[row][column]
                    applyLabel(to: cellElement, cell: cell, header: headerText[column], headerCellElements: &headerCellElements)
                    cellElements.append(cellElement)
                    cellsByColumn[column].append(cellElement)
                }
                rowElement.setAccessibilityChildren(cellElements)
                rowElements.append(rowElement)
            }

            let columnElements = (0..<grid.columnCount).map { column -> TableCellAccessibilityElement in
                let columnElement = liveFrameElement(
                    role: .column, node: .column(table: grid.table, column: column))
                columnElement.setAccessibilityParent(tableElement)
                columnElement.setAccessibilityIndex(column)
                columnElement.setAccessibilityChildren(cellsByColumn[column])
                return columnElement
            }

            tableElement.setAccessibilityRows(rowElements)
            tableElement.setAccessibilityColumns(columnElements)
            tableElement.setAccessibilityRowCount(grid.rowCount)
            tableElement.setAccessibilityColumnCount(grid.columnCount)
            tableElement.setAccessibilityColumnHeaderUIElements(headerCellElements)
            // Generic children are rows only — columns are reachable through the
            // typed accessibilityColumns attribute, and listing cells under both
            // parents makes non-table-aware AX clients traverse everything twice.
            tableElement.setAccessibilityChildren(rowElements)
            return tableElement
        }
    }

    private static func interpolateEmptyAxes(
        _ grid: TableAXGrid, tableRect: NSRect, rowRects: inout [NSRect?], columnRects: inout [NSRect?]
    ) {
        // Interpolate rows/columns with no populated cell (a valid GFM
        // all-empty row like `|  |  |` emits no runs): the row still
        // occupies the gap between its populated neighbors, and leaving it
        // frameless would make VoiceOver render its cells at the screen
        // origin. Edges clamp to the table rect; adjacent empty rows share
        // the same gap rect (they genuinely occupy the same visual band).
        for row in 0..<grid.rowCount where rowRects[row] == nil {
            let prevMaxY =
                (0..<row).reversed()
                .compactMap { rowRects[$0]?.maxY }.first ?? tableRect.minY
            let nextMinY =
                ((row + 1)..<grid.rowCount)
                .compactMap { rowRects[$0]?.minY }.first ?? tableRect.maxY
            rowRects[row] = NSRect(
                x: tableRect.minX, y: prevMaxY,
                width: tableRect.width, height: max(nextMinY - prevMaxY, 0)
            )
        }
        for column in 0..<grid.columnCount where columnRects[column] == nil {
            let prevMaxX =
                (0..<column).reversed()
                .compactMap { columnRects[$0]?.maxX }.first ?? tableRect.minX
            let nextMinX =
                ((column + 1)..<grid.columnCount)
                .compactMap { columnRects[$0]?.minX }.first ?? tableRect.maxX
            columnRects[column] = NSRect(
                x: prevMaxX, y: tableRect.minY,
                width: max(nextMinX - prevMaxX, 0), height: tableRect.height
            )
        }
    }

    private static func recordFrames(_ grid: TableAXGrid, rowRects: [NSRect?], columnRects: [NSRect?], frames: inout [TableAXNode: NSRect])
    {
        for row in 0..<grid.rowCount {
            if let rect = rowRects[row] {
                frames[.row(table: grid.table, row: row)] = rect
            }
        }
        for column in 0..<grid.columnCount {
            if let rect = columnRects[column] {
                frames[.column(table: grid.table, column: column)] = rect
            }
        }
        for row in 0..<grid.rowCount {
            for column in 0..<grid.columnCount {
                let node = TableAXNode.cell(table: grid.table, row: row, column: column)
                if let cell = grid.cells[row][column] {
                    frames[node] = cell.rect
                } else if let rowRect = rowRects[row], let columnRect = columnRects[column] {
                    frames[node] = NSRect(
                        x: columnRect.minX, y: rowRect.minY,
                        width: columnRect.width, height: rowRect.height
                    )
                }
            }
        }
    }

    private func columnHeaders(in grid: TableAXGrid) -> [Int: String] {
        // Header text per column, for the header-association labels VoiceOver
        // reads on body cells ("Status: Active") — kept from the shipped
        // slice so a cell remains meaningful even outside table navigation.
        var headerText: [Int: String] = [:]
        for column in 0..<grid.columnCount {
            for row in 0..<grid.rowCount where grid.cells[row][column]?.grid.isHeader == true {
                headerText[column] = grid.cells[row][column]?.text
                break
            }
        }

        return headerText
    }

    private func applyLabel(
        to cellElement: TableCellAccessibilityElement, cell: LogicalTableCell?, header: String?,
        headerCellElements: inout [TableCellAccessibilityElement]
    ) {
        let text = cell?.text ?? ""
        if cell?.grid.isHeader == true {
            cellElement.setAccessibilityLabel(
                text.isEmpty
                    ? String(
                        localized: "column header",
                        comment:
                            "VoiceOver label for an empty table header cell")
                    : String(
                        localized: "\(text), column header",
                        comment:
                            "VoiceOver label for a table header cell; the variable is the header text"
                    ))
            headerCellElements.append(cellElement)
        } else if let header, !header.isEmpty, !text.isEmpty {
            cellElement.setAccessibilityLabel(
                String(
                    localized: "\(header): \(text)",
                    comment:
                        "VoiceOver label for a table body cell: column header, then cell text"
                ))
        } else {
            cellElement.setAccessibilityLabel(text)
        }
    }

    private func liveFrameElement(
        role: NSAccessibility.Role, node: TableAXNode
    ) -> TableCellAccessibilityElement {
        let element = TableCellAccessibilityElement()
        element.setAccessibilityRole(role)
        element.frameProvider = { [weak self] in
            guard let self, let window = self.window,
                let rect = self.tableAXFrames[node]
            else { return .zero }
            return window.convertToScreen(self.convert(rect, to: nil))
        }
        return element
    }

}
