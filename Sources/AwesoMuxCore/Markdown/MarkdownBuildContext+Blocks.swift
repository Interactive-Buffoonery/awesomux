import Foundation
import Markdown

extension MarkdownBuildContext {
    // MARK: Block visitor

    func blockIsFrontMatter(_ node: any Markup) -> Bool {
        guard let frontMatterRange, let range = mapper.byteRange(of: node) else { return false }
        return frontMatterRange.lowerBound <= range.lowerBound
            && range.upperBound <= frontMatterRange.upperBound
    }

    mutating func visitBlock(_ node: any Markup) {
        switch node {
        case let heading as Heading:
            visitInlineChildren(of: heading, level: heading.level)

        case let paragraph as Paragraph:
            visitInlineChildren(of: paragraph, level: nil)

        case let code as CodeBlock:
            visitCodeBlock(code)

        case let quote as BlockQuote:
            visitBlockQuote(quote)

        case let list as UnorderedList:
            visitUnorderedList(list)

        case let list as OrderedList:
            visitOrderedList(list)

        case let table as Table:
            visitTable(table)

        case let html as HTMLBlock:
            // A document-level marker nested in a blockquote or list item
            // (the top-level case is consumed in build() before separators).
            // Non-annotation HTML blocks keep their old behavior: no runs.
            _ = consumeAnnotationBlock(html)

        default:
            for child in node.children { visitBlock(child) }
        }
    }

    private mutating func visitInlineChildren(of block: any Markup, level: Int?) {
        for child in block.children {
            visitInline(child, style: MarkdownInlineStyle(), heading: level, enclosing: mapper.byteRange(of: child))
        }
    }

    private mutating func visitCodeBlock(_ code: CodeBlock) {
        // Trim trailing newline that swift-markdown appends to code strings.
        let rawCode = code.code
        let trimmed = rawCode.hasSuffix("\n") ? String(rawCode.dropLast()) : rawCode
        // Source range spans the entire fenced block (including fences) → preciseMapping = false.
        let blockRange = mapper.byteRange(of: code)
        // The whole info string, so ```` ```diff title="x" ```` still counts.
        let language = code.language?.split(whereSeparator: \.isWhitespace).first?.lowercased()
        guard language == "diff" || language == "patch" else {
            emitLeaf(text: trimmed, style: .code, inline: MarkdownInlineStyle(), source: blockRange, enclosing: blockRange)
            return
        }
        // A diff fence becomes one run per line so the view can color each
        // line by its prefix. Each line gets its own source range when the
        // fence body can be located verbatim in the source, so the scroll
        // anchor's intra-run walk still lands on the line the
        // reader was on; `enclosing` stays the whole fence so selection
        // snapping treats it as one unit either way. An indented fence
        // strips leading whitespace from its lines and cannot be located
        // verbatim, so it falls back to the block range for every line.
        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
        var cursor = fenceBodyStart(blockRange: blockRange, body: trimmed)
        for (index, line) in lines.enumerated() {
            if index > 0 {
                runs.append(
                    RenderedRun(
                        text: "\n", style: .blockSeparator, monospaced: true,
                        sourceRange: nil, enclosingRange: nil, preciseMapping: false
                    ))
            }
            // Past the cap, the remainder is one plain code run: a diff of
            // half a million two-byte lines fits every byte budget and would
            // otherwise become a million runs the view has to style.
            if index == AttributedMarkdownBuilder.maximumDiffFenceLines {
                let rest = lines[index...].joined(separator: "\n")
                emitLeaf(text: rest, style: .code, inline: MarkdownInlineStyle(), source: blockRange, enclosing: blockRange)
                break
            }
            let lineRange = cursor.map { $0..<($0 + line.utf8.count) }
            cursor = cursor.map { $0 + line.utf8.count + 1 }
            emitLeaf(
                text: String(line), style: .diffLine(DiffLineKind(line: line)),
                inline: MarkdownInlineStyle(), source: lineRange ?? blockRange, enclosing: blockRange
            )
        }
    }

    private mutating func visitUnorderedList(_ list: UnorderedList) {
        // Separate items with a block separator, but NOT after the last item: the
        // build() loop already inserts a separator before the next top-level block,
        // and a list that ends the document should not leave an orphan trailing run.
        var firstItem = true
        for item in list.listItems {
            if !firstItem { emitSeparator() }
            firstItem = false
            let bullet: String
            switch item.checkbox {
            case .checked:
                completedTaskCount += 1
                taskCount += 1
                bullet = "☑\u{00A0}"
            case .unchecked:
                taskCount += 1
                bullet = "☐\u{00A0}"
            case nil:
                bullet = "•\u{00A0}"
            }
            runs.append(
                RenderedRun(
                    text: bullet,
                    style: .listBullet,
                    sourceRange: nil,
                    enclosingRange: nil,
                    preciseMapping: false
                ))
            var firstChild = true
            for child in item.children {
                if !firstChild { emitSeparator() }
                firstChild = false
                visitBlock(child)
            }
        }
    }

    private mutating func visitOrderedList(_ list: OrderedList) {
        var number = Int(list.startIndex)
        var firstItem = true
        for item in list.listItems {
            if !firstItem { emitSeparator() }
            firstItem = false
            let label = "\(number).\u{00A0}"
            runs.append(
                RenderedRun(
                    text: label,
                    style: .listNumber("\(number)."),
                    sourceRange: nil,
                    enclosingRange: nil,
                    preciseMapping: false
                ))
            var firstChild = true
            for child in item.children {
                if !firstChild { emitSeparator() }
                firstChild = false
                visitBlock(child)
            }
            number += 1
        }
    }

    private mutating func visitBlockQuote(_ quote: BlockQuote) {
        var first = true
        for child in quote.children {
            if !first { emitSeparator() }
            first = false
            visitBlock(child)
        }
    }
}
