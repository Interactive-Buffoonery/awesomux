import Testing
@testable import AwesoMuxCore

@Suite("LineDiffCount")
struct LineDiffCountTests {
    private struct ExternalEditCase {
        let old: String?
        let new: String
        let isSelfWrite: Bool
        let expected: LineDiffCount.ExternalEdit?
    }

    @Test(
        arguments: [
            ExternalEditCase(old: "a", new: "a\nb", isSelfWrite: true, expected: nil),
            ExternalEditCase(old: nil, new: "a", isSelfWrite: false, expected: nil),
            ExternalEditCase(old: "a", new: "a", isSelfWrite: false, expected: nil),
            ExternalEditCase(
                old: Array(repeating: "old", count: LineDiffCount.maxDiffLines).joined(separator: "\n"),
                new: Array(repeating: "new", count: LineDiffCount.maxDiffLines).joined(separator: "\n"),
                isSelfWrite: false, expected: .exact(LineDiffCount(added: 2_000, removed: 2_000))
            ),
            ExternalEditCase(
                old: Array(repeating: "line", count: LineDiffCount.maxDiffLines + 1).joined(separator: "\n"), new: "line",
                isSelfWrite: false, expected: .countUnavailable),
            ExternalEditCase(
                old: "line", new: Array(repeating: "line", count: LineDiffCount.maxDiffLines + 1).joined(separator: "\n"),
                isSelfWrite: false, expected: .countUnavailable),
        ])
    private func externalEdits(scenario: ExternalEditCase) {
        let old = scenario.old
        let new = scenario.new
        let isSelfWrite = scenario.isSelfWrite
        let expected = scenario.expected
        #expect(LineDiffCount.forExternalEdit(old: old, new: new, isSelfWrite: isSelfWrite) == expected)
    }

    // Oversized inputs stay out of the arguments: Swift Testing prints them in
    // each case's name, and a 2 MB log line wedges the hosted CI runner.
    @Test func oversizedSideIsUncountable() {
        let oversized = String(repeating: "a", count: LineDiffCount.maxDiffBytes + 1)
        #expect(LineDiffCount.forExternalEdit(old: oversized, new: "a", isSelfWrite: false) == .countUnavailable)
        #expect(LineDiffCount.forExternalEdit(old: "a", new: oversized, isSelfWrite: false) == .countUnavailable)
    }

}
