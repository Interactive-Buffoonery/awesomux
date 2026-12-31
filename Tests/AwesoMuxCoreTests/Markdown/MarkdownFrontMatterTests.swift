import Testing
@testable import AwesoMuxCore

@Suite("MarkdownFrontMatter")
struct MarkdownFrontMatterTests {
    private struct FrontMatterCase {
        let source: String
        let range: Range<Int>?
        let metadata: String?
        let body: String?
    }

    @Test(
        arguments: [
            FrontMatterCase(
                source: "---\nname: example\ndescription: test\n---\n\n# Title", range: 0..<40,
                metadata: "name: example\ndescription: test", body: "\n# Title"),
            FrontMatterCase(source: "---\n# Title", range: nil, metadata: nil, body: nil),
            FrontMatterCase(source: "# Title\n\n---\nname: example\n---", range: nil, metadata: nil, body: nil),
            FrontMatterCase(source: "\u{FEFF}---\nname: example\n---\nBody", range: 0..<25, metadata: "name: example", body: "Body"),
            FrontMatterCase(source: "---\nname: example\n...\nBody", range: 0..<22, metadata: "name: example", body: "Body"),
            FrontMatterCase(source: "---\nname: example\n---\r", range: 0..<22, metadata: "name: example", body: ""),
            FrontMatterCase(source: "---\nname: example\n...\r", range: 0..<22, metadata: "name: example", body: ""),
            FrontMatterCase(source: "---\r\nname: example\n...\r\nBody\r\n", range: 0..<24, metadata: "name: example", body: "Body\r\n"),
            FrontMatterCase(source: "---\r\n---\r\nBody", range: 0..<10, metadata: "", body: "Body"),
            FrontMatterCase(source: "---\r\nname: example\r\nBody", range: nil, metadata: nil, body: nil),
        ])
    private func frontMatter(scenario: FrontMatterCase) {
        let source = scenario.source
        let range = scenario.range
        let metadata = scenario.metadata
        let body = scenario.body
        let parsed = MarkdownFrontMatter.parse(source)
        #expect(parsed?.fullRange == range)
        #expect(parsed?.metadataText == metadata)
        #expect(parsed?.body.utf8.map { $0 } == body?.utf8.map { $0 })
    }

    @Test("parses CRLF front matter without changing body bytes")
    func crlfFrontMatterPreservesBodyBytes() throws {
        let source = "---\r\nname: example\r\n---\r\nBody\r\n"
        let frontMatter = try #require(MarkdownFrontMatter.parse(source))
        #expect(frontMatter.metadataText == "name: example")
        #expect(frontMatter.body.utf8.elementsEqual("Body\r\n".utf8))
        #expect(frontMatter.fullRange == 0..<"---\r\nname: example\r\n---\r\n".utf8.count)

        let document = AttributedMarkdownBuilder.build(source)
        let bodyRuns = document.runs.filter { $0.style == .body && $0.text == "Body" }

        #expect(document.runs.filter { $0.style == .frontMatter }.map(\.text) == ["name: example"])
        #expect(bodyRuns.count == 1)
        #expect(bodyRuns.first?.sourceRange?.lowerBound == frontMatter.fullRange.upperBound)
    }
}
