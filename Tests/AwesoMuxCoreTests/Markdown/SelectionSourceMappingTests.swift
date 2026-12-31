import Testing
@testable import AwesoMuxCore

@Suite("SelectionSourceMapping")
struct SelectionSourceMappingTests {
    private func sourceSlice(_ source: String, _ range: Range<Int>) throws -> String {
        try #require(String(validating: Array(source.utf8)[range], as: UTF8.self))
    }

    private struct SelectionCase {
        let source: String
        let range: Range<Int>
        let expected: String?
    }

    @Test(
        arguments: [
            SelectionCase(source: "fix the loader now", range: 8..<11, expected: "loa"),
            SelectionCase(source: "a **b** c", range: 2..<5, expected: "**b** c"),
            SelectionCase(source: "see `foo` ok", range: 4..<6, expected: "`foo`"),
            SelectionCase(source: "- a\n- b", range: 0..<2, expected: nil), SelectionCase(source: "- a\n- b", range: 3..<3, expected: nil),
            SelectionCase(source: "alpha\n\nbeta", range: 3..<9, expected: nil),
            SelectionCase(source: "a\nb", range: 0..<3, expected: "a\nb"),
            SelectionCase(source: "| A | B |\n| - | - |\n| xx | y |", range: 4..<6, expected: "xx"),
            SelectionCase(source: "| A | B |\n| - | - |\n| x | y |", range: 4..<7, expected: nil),
            SelectionCase(source: "| A | B |\n| - | - |\n| x | y |", range: 0..<5, expected: nil),
            SelectionCase(source: "😀", range: 0..<1, expected: nil), SelectionCase(source: "😀", range: 1..<2, expected: nil),
            SelectionCase(source: "😀😀", range: 1..<3, expected: nil),
            SelectionCase(source: "😀", range: 0..<2, expected: "😀"), SelectionCase(source: "😀 **bold**", range: 1..<7, expected: nil),
            SelectionCase(source: "e\u{301}x", range: 1..<2, expected: "\u{301}"), SelectionCase(source: "éx", range: 0..<1, expected: "é"),
        ])
    private func selectionSpans(scenario: SelectionCase) throws {
        let source = scenario.source
        let range = scenario.range
        let expected = scenario.expected
        let span = SelectionSourceMapping.sourceSpan(forSelectedUTF16: range, in: AttributedMarkdownBuilder.build(source))
        if let expected {
            let bytes = try #require(span)
            #expect(try sourceSlice(source, bytes).utf8.elementsEqual(expected.utf8))
        } else {
            #expect(span == nil)
        }
    }

    private struct AnchorCase {
        let source: String
        let rendered: Int?
        let expectedByte: Int?
        let byte: Int?
        let expectedRendered: Int?
        let entity: Bool
    }

    @Test(
        arguments: [
            AnchorCase(source: "one two three four five", rendered: 8, expectedByte: 8, byte: 8, expectedRendered: 8, entity: false),
            AnchorCase(source: "héllo 👋 wörld", rendered: 9, expectedByte: 12, byte: 12, expectedRendered: 9, entity: false),
            AnchorCase(source: "héllo 👋 wörld", rendered: 7, expectedByte: 7, byte: 9, expectedRendered: 6, entity: false),
            AnchorCase(source: "héllo 👋 wörld", rendered: 6, expectedByte: 7, byte: 7, expectedRendered: 6, entity: false),
            AnchorCase(
                source: "aaa &amp; " + (1...80).map { "w\($0)" }.joined(separator: " "), rendered: 40, expectedByte: nil, byte: nil,
                expectedRendered: 40, entity: true),
            AnchorCase(source: "- alpha", rendered: 0, expectedByte: 2, byte: nil, expectedRendered: nil, entity: false),
            AnchorCase(source: "- alpha", rendered: 2, expectedByte: 2, byte: nil, expectedRendered: nil, entity: false),
            AnchorCase(source: "alpha\n\n---", rendered: nil, expectedByte: nil, byte: nil, expectedRendered: nil, entity: false),
        ])
    private func scrollAnchors(scenario: AnchorCase) throws {
        let source = scenario.source
        let rendered = scenario.rendered
        let expectedByte = scenario.expectedByte
        let byte = scenario.byte
        let expectedRendered = scenario.expectedRendered
        let entity = scenario.entity
        let doc = AttributedMarkdownBuilder.build(source)
        if rendered == nil {
            #expect(doc.runs.last?.sourceRange == nil)
            let end = doc.runs.reduce(0) { $0 + $1.text.utf16.count }
            #expect(SelectionSourceMapping.sourceOffset(forRenderedUTF16: end - 1, in: doc) == nil)
            return
        }
        let renderedOffset = try #require(rendered)
        let captured = try #require(SelectionSourceMapping.sourceOffset(forRenderedUTF16: renderedOffset, in: doc))
        if entity {
            #expect(captured > 10)
            #expect(SelectionSourceMapping.renderedUTF16Offset(forSourceOffset: captured, in: doc) == expectedRendered)
        } else {
            #expect(captured == expectedByte)
            if let byte {
                #expect(SelectionSourceMapping.renderedUTF16Offset(forSourceOffset: byte, in: doc) == expectedRendered)
            }
        }
    }

    @Test("valid Unicode scalar selections map exactly and preserve bytes when annotated")
    func unicodeScalarSelectionsAndAnnotationInsertion() throws {
        let source = "😀 test"
        let document = AttributedMarkdownBuilder.build(source)
        let span = try #require(SelectionSourceMapping.sourceSpan(forSelectedUTF16: 0..<2, in: document))
        let output = try #require(
            PlanAnnotationWriter.insertingAnnotation(
                in: source, span: span, author: .user, payload: "keep emoji", id: "w8p2"
            ))
        #expect(output.source == "<mark>😀</mark><!-- AMX id=w8p2 by=user: keep emoji --> test")
    }

    @Test("adjacent-but-not-overlapping spans do not trip the nested-mark check")
    func adjacentSpansDoNotTouch() {
        // Classic off-by-one trap for range-overlap logic: a selection that
        // ends exactly where a mark starts (or starts exactly where it ends)
        // is adjacent, not nested, and must stay annotatable.
        let src = "see <mark>this</mark><!-- USER COMMENT 1: x --> ok"
        let doc = AttributedMarkdownBuilder.build(src)
        // "this" occupies source bytes 10..<14 (after "see <mark>").
        #expect(SelectionSourceMapping.spanTouchesExistingMark(4..<10, in: doc) == false)
        #expect(SelectionSourceMapping.spanTouchesExistingMark(14..<18, in: doc) == false)
        // One byte of overlap on either edge trips it.
        #expect(SelectionSourceMapping.spanTouchesExistingMark(9..<11, in: doc) == true)
        #expect(SelectionSourceMapping.spanTouchesExistingMark(13..<15, in: doc) == true)
    }
}
