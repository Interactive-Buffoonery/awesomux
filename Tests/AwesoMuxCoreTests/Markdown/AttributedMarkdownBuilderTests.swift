import Testing
@testable import AwesoMuxCore

@Suite("AttributedMarkdownBuilder")
struct AttributedMarkdownBuilderTests {
    private func sourceSlice(_ source: String, _ range: Range<Int>) throws -> String {
        try #require(String(validating: Array(source.utf8)[range], as: UTF8.self))
    }

    private struct MappingCase {
        let source: String
        let text: String
        let precise: Bool
        let slice: String
        let enclosing: String?
    }

    @Test(
        arguments: [
            MappingCase(source: "a **b** c", text: "b", precise: true, slice: "b", enclosing: "**b**"),
            MappingCase(source: "see `foo` ok", text: "foo", precise: false, slice: "`foo`", enclosing: nil),
            MappingCase(source: "a &amp; b", text: "a & b", precise: false, slice: "a &amp; b", enclosing: nil),
        ])
    private func preciseMappings(scenario: MappingCase) throws {
        let source = scenario.source
        let text = scenario.text
        let precise = scenario.precise
        let slice = scenario.slice
        let enclosing = scenario.enclosing
        let run = try #require(AttributedMarkdownBuilder.build(source).runs.first { $0.text == text })
        #expect(run.preciseMapping == precise)
        #expect(try sourceSlice(source, try #require(run.sourceRange)) == slice)
        if let enclosing { #expect(try sourceSlice(source, try #require(run.enclosingRange)) == enclosing) }
    }

    private struct MarkCase {
        let source: String
        let marked: [String]
        let payload: String?
        let unmarked: [String]
    }

    @Test(
        arguments: [
            MarkCase(
                source: "<mark>a</mark> then <mark>b</mark><!-- USER COMMENT 1: note -->", marked: ["b"], payload: "note", unmarked: ["a"]),
            MarkCase(
                source: "<mark>a</mark><!-- USER COMMENT 1: first --> and <mark>b</mark><!-- USER COMMENT 1: second -->", marked: ["a"],
                payload: "first", unmarked: ["b"]),
            MarkCase(source: "<mark>a</mark></mark><!-- USER COMMENT 1: note -->", marked: ["a"], payload: "note", unmarked: []),
            MarkCase(source: "<mark>a</mark><!-- USER COMMENT 0: x -->", marked: [], payload: nil, unmarked: ["a"]),
        ])
    private func malformedMarks(scenario: MarkCase) {
        let source = scenario.source
        let marked = scenario.marked
        let payload = scenario.payload
        let unmarked = scenario.unmarked
        let doc = AttributedMarkdownBuilder.build(source)
        #expect(doc.runs.filter { $0.markID == "1" }.map(\.text) == marked)
        #expect(doc.annotation(id: "1")?.payload == payload)
        for text in unmarked { #expect(doc.runs.first { $0.text == text }?.markID == nil) }
        if payload == nil { #expect(doc.annotations.isEmpty) }
    }

    @Test(arguments: [
        ("> | L | R |\n> | :- | -: |\n> | a | b |", TableColumnAlignment.left),
        ("| A | B |\r\n| :-: | -: |\r\n| x | y |\r\n", .center),
        ("| A | B |\n| :-: | -: |\n| x | y |\r| q | z |\r\r\n\u{10400}\u{10400}\u{10400}\n", .center),
        ("Intro 🎉🎉 with 日本語テスト before the table.\n\n| A | B |\n| :-: | -: |\n| x | y |\n", .center),
    ])
    func tableAlignments(source: String, firstColumn: TableColumnAlignment) {
        let doc = AttributedMarkdownBuilder.build(source)
        for (column, expected) in [firstColumn, .right].enumerated() {
            let alignment = doc.runs.lazy.compactMap { run -> TableColumnAlignment? in
                switch run.style {
                case let .tableHeader(_, _, index, alignment) where index == column: return alignment
                case let .tableCell(_, _, index, alignment) where index == column: return alignment
                default: return nil
                }
            }.first
            #expect(alignment == expected)
        }
    }

    @Test(arguments: [
        ("--- a comment", DiffLineKind.removed), ("---", .removed), ("+++i", .added),
        ("--- a/x", .meta), ("+++ b/x", .meta), ("@@", .hunk),
    ])
    func diffLineKinds(line: String, expected: DiffLineKind) {
        #expect(DiffLineKind(line: line[...]) == expected)
    }

    @Test("a pipe in a comment note cannot split a table row")
    func pipeInNoteInsideTableCell() throws {
        let src = "| A | B |\n| - | - |\n| xx | y |"
        let cell = try #require(AttributedMarkdownBuilder.build(src).runs.first { $0.text == "xx" })
        let span = try #require(cell.sourceRange)
        let (commented, id) = try #require(
            PlanAnnotationWriter.insertingAnnotation(
                in: src, span: span, author: .user, payload: "too wide | fix"
            ))
        let doc = AttributedMarkdownBuilder.build(commented)
        // The marker survives as one inline HTML comment (unescaped, the pipe splits
        // the row: phantom column, comment vanishes, trailing cell dropped)…
        #expect(doc.annotation(id: id)?.payload == "too wide | fix")
        #expect(try #require(doc.runs.first { $0.markID == id }).text == "xx")
        // …and the table keeps exactly its two columns.
        let cells = doc.runs.compactMap { run -> (text: String, col: Int)? in
            guard let position = run.style.tableCellPosition else { return nil }
            return (run.text, position.column)
        }
        #expect(cells.contains { $0.text == "y" && $0.col == 1 })
        #expect(cells.allSatisfy { $0.col <= 1 })
    }

    @Test("an indented diff fence falls back to the whole-fence range rather than guessing")
    func indentedDiffFenceKeepsBlockRange() throws {
        let src = "- item\n\n   ```diff\n   +a\n   +b\n   ```\n"
        let doc = AttributedMarkdownBuilder.build(src)
        let lines = doc.runs.filter { if case .diffLine = $0.style { return true } else { return false } }
        #expect(lines.count == 2)
        for line in lines {
            #expect(!line.preciseMapping)
            #expect(line.sourceRange == line.enclosingRange)
        }
    }
}
