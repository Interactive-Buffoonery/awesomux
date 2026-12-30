import Foundation
import Markdown

extension MarkdownBuildContext {
    // MARK: Table visitor

    /// Emit a GFM table as flat cell runs plus synthetic `\t` (between cells) and
    /// `\n` (end of row) separators. Cell content is emitted through `visitInline`
    /// so bold/links/inline-code inside cells work AND each cell's text carries its
    /// own `sourceRange` — keeping cells commentable via source selection.
    ///
    /// swift-markdown's typed accessors (`table.head`, `table.body`,
    /// `columnAlignments`) are internal to the Markdown module, so we traverse the
    /// public `children` instead: a Table's children are its Head then Body; a
    /// Head/Row's children are Cells; a Cell's children are inline nodes. Column
    /// alignment is likewise unreachable via the API, so it's parsed from the
    /// source delimiter row (`parseColumnAlignments`).
    mutating func visitTable(_ table: Table) {
        let serial = tableSerial
        tableSerial += 1

        let alignments = parseColumnAlignments(for: table)
        func alignment(forColumn column: Int) -> TableColumnAlignment {
            column < alignments.count ? alignments[column] : .left
        }

        var row = 0

        // A Table's children are [Head, Body]; a Head is itself the header row.
        for section in table.children {
            if section is Table.Head {
                emitTableRow(
                    section, table: serial, row: row, isHeader: true,
                    alignment: alignment)
                row += 1
            } else if section is Table.Body {
                for bodyRow in section.children {
                    emitTableRow(
                        bodyRow, table: serial, row: row, isHeader: false,
                        alignment: alignment)
                    row += 1
                }
            }
        }
    }

    /// Emit one table row (a Head or a Body Row). Cells are `\t`-separated within
    /// the row; the row is terminated by a `\n`.
    mutating func emitTableRow(
        _ rowNode: any Markup,
        table: Int,
        row: Int,
        isHeader: Bool,
        alignment: (Int) -> TableColumnAlignment
    ) {
        if row > 0 {
            // Terminate the previous row's paragraph. Synthetic: no source range.
            runs.append(
                RenderedRun(
                    text: "\n", style: .blockSeparator,
                    sourceRange: nil, enclosingRange: nil, preciseMapping: false
                ))
        }

        var column = 0
        for cell in rowNode.children {
            if column > 0 {
                // Column break inside the row. Synthetic tab; the row's tab-stop
                // paragraph style turns it into the next column.
                runs.append(
                    RenderedRun(
                        text: "\t", style: .blockSeparator,
                        sourceRange: nil, enclosingRange: nil, preciseMapping: false
                    ))
            }
            let style: RunStyle =
                isHeader
                ? .tableHeader(table: table, row: row, column: column, alignment: alignment(column))
                : .tableCell(table: table, row: row, column: column, alignment: alignment(column))
            emitTableCell(cell, style: style)
            column += 1
        }
    }

    /// Emit a single cell's inline content via `visitInline`, then post-stamp the
    /// table style onto every run just emitted. Mirrors the mark-stamping trick
    /// (`handleInlineHTML`) of bookmarking `runs.count` and rewriting by index.
    /// An empty cell emits no content run; its column is still advanced by the
    /// surrounding tab/newline separators.
    mutating func emitTableCell(_ cell: any Markup, style: RunStyle) {
        let start = runs.count
        for child in cell.children {
            visitInline(child, style: MarkdownInlineStyle(), heading: nil, enclosing: mapper.byteRange(of: child))
        }
        for idx in start..<runs.count {
            // A code run must render monospaced even after re-styling to a table cell.
            // `.code` lives in `style`, which we overwrite here for grid membership, so
            // carry the code-ness onto the orthogonal `monospaced` trait first.
            if case .code = runs[idx].style { runs[idx].monospaced = true }
            runs[idx].style = style
        }
    }

    /// Parse per-column alignment from the table's source delimiter row. The
    /// `columnAlignments` API is internal to swift-markdown, so we read the second
    /// line of the table's source range (the `| :- | -: |` separator) and classify
    /// each column by its leading/trailing colon. Returns `.left` for any column
    /// whose delimiter has no colon, and an empty array if the delimiter can't be
    /// located (callers default missing columns to `.left`).
    func parseColumnAlignments(for table: Table) -> [TableColumnAlignment] {
        // Slice the source's UTF-8 view instead of materializing every document
        // byte once per table (N tables used to mean N full-document copies).
        guard let range = mapper.byteRange(of: table),
            range.upperBound <= source.utf8.count
        else { return [] }
        guard
            let tableText = String(
                bytes: source.utf8.dropFirst(range.lowerBound).prefix(range.count),
                encoding: .utf8
            )
        else { return [] }
        // Split on any newline CHARACTER, not the "\n" scalar: in Swift `\r\n` is a
        // single grapheme cluster, so `split(separator: "\n")` never matches in a
        // CRLF file and the whole table collapses to one "line" — every column
        // silently loses its alignment.
        let lines = tableText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count >= 2 else { return [] }
        // A GFM delimiter cell contains only `-`, `:`, and spaces. Splitting the raw
        // line on `|` and keeping ONLY cells that match that shape drops any block
        // prefix (`> ` for a blockquoted table, list indentation) that would otherwise
        // become a phantom leading column and shift every real column's alignment.
        let delimiterCell = Set(":- \t")
        return lines[1]
            .split(separator: "|", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { cell in !cell.isEmpty && cell.allSatisfy { delimiterCell.contains($0) } && cell.contains("-") }
            .map { trimmed -> TableColumnAlignment in
                let leading = trimmed.hasPrefix(":")
                let trailing = trimmed.hasSuffix(":")
                switch (leading, trailing) {
                case (true, true): return .center
                case (false, true): return .right
                default: return .left
                }
            }
    }

    // MARK: Inline visitor

    mutating func visitInline(
        _ node: any Markup,
        style: MarkdownInlineStyle,
        heading: Int?,
        enclosing: Range<Int>?
    ) {
        switch node {
        case let text as Text:
            let runStyle: RunStyle = heading.map { .heading(level: $0) } ?? .body
            emitLeaf(
                text: text.string,
                style: runStyle,
                inline: style,
                source: mapper.byteRange(of: text),
                enclosing: enclosing
            )

        case let code as InlineCode:
            // Use the outer node range (including backticks) so preciseMapping = false.
            let outerRange = mapper.byteRange(of: code)
            emitLeaf(
                text: code.code,
                style: .code,
                inline: style,
                source: outerRange,
                enclosing: enclosing ?? outerRange
            )

        case is SoftBreak:
            runs.append(
                RenderedRun(
                    text: " ",
                    style: .blockSeparator,
                    sourceRange: nil,
                    enclosingRange: nil,
                    preciseMapping: false
                ))

        case is LineBreak:
            runs.append(
                RenderedRun(
                    text: "\n",
                    style: .blockSeparator,
                    sourceRange: nil,
                    enclosingRange: nil,
                    preciseMapping: false
                ))

        case let html as InlineHTML:
            handleInlineHTML(html.rawHTML)

        case let image as Image:
            // Emit alt text as plain body run; no image loading.
            let alt = image.plainText
            if !alt.isEmpty {
                emitLeaf(text: alt, style: .body, inline: style, source: mapper.byteRange(of: image), enclosing: enclosing)
            }

        default:
            let childStyle = style.applying(node)
            for child in node.children {
                visitInline(child, style: childStyle, heading: heading, enclosing: enclosing)
            }
        }
    }
}

private extension MarkdownInlineStyle {
    func applying(_ node: any Markup) -> Self {
        var result = self
        switch node {
        case is Strong: result.bold = true
        case is Emphasis: result.italic = true
        case is Strikethrough: result.strike = true
        case let link as Link: result.link = link.destination
        default: break
        }
        return result
    }
}
