import Testing
@testable import awesoMux

@Suite("Terminal insertion escaping")
struct TerminalInsertionEscapingTests {
    @Test(
        "escapes shell characters that share a grapheme with their neighbor",
        arguments: [
            ("a\r\nb", "a$'\\r'$'\\n'b"),
            ("a;\u{301}b", "a\\;\u{301}b"),
        ])
    func escapesInsideGraphemeClusters(input: String, expected: String) {
        #expect(Array(TerminalInsertionEscaping.escape(input).utf8) == Array(expected.utf8))
    }
}
