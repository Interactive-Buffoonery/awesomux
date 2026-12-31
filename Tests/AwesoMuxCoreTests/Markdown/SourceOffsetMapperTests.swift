import Testing
@testable import AwesoMuxCore

@Suite("SourceOffsetMapper")
struct SourceOffsetMapperTests {
    private struct SourceOffsetCase {
        let source: String
        let line: Int
        let column: Int
        let expected: Int?
    }

    @Test(
        arguments: [
            SourceOffsetCase(source: "abc\ndef", line: 1, column: 1, expected: 0),
            SourceOffsetCase(source: "abc\ndef", line: 1, column: 3, expected: 2),
            SourceOffsetCase(source: "abc\ndef", line: 2, column: 1, expected: 4),
            SourceOffsetCase(source: "é!\nx", line: 1, column: 3, expected: 2),
            SourceOffsetCase(source: "é!\nx", line: 2, column: 1, expected: 4),
            SourceOffsetCase(source: "abc", line: 9, column: 1, expected: nil),
            SourceOffsetCase(source: "abc", line: 1, column: 99, expected: nil),
            SourceOffsetCase(source: "abc\ndef", line: 1, column: 5, expected: nil),
        ])
    private func sourceOffsets(scenario: SourceOffsetCase) {
        let source = scenario.source
        let line = scenario.line
        let column = scenario.column
        let expected = scenario.expected
        #expect(SourceOffsetMapper(source: source).utf8Offset(forLine: line, column: column) == expected)
    }

}
