import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("MarkdownSelfWriteRegistry")
struct MarkdownSelfWriteRegistryTests {
    private let url = URL(fileURLWithPath: "/tmp/awesomux-plan.md")
    private let now = ContinuousClock.now

    private struct WriteContextCase {
        let writes: [String]
        let reads: [String]
        let seconds: Int
        let expected: [MarkdownSelfWriteContext?]
    }

    @Test(
        arguments: [
            WriteContextCase(
                writes: ["self"], reads: ["self"], seconds: 0, expected: [MarkdownSelfWriteContext(source: "self", isSelfWrite: true)]),
            WriteContextCase(
                writes: ["self"], reads: ["self", "self"], seconds: 0,
                expected: [.init(source: "self", isSelfWrite: true), .init(source: "self", isSelfWrite: true)]),
            WriteContextCase(
                writes: ["first", "second"], reads: ["second", "first"], seconds: 1,
                expected: [.init(source: "second", isSelfWrite: true), .init(source: "second", isSelfWrite: false)]
            ),
            WriteContextCase(writes: ["self"], reads: ["self"], seconds: 6, expected: [nil]),
            WriteContextCase(writes: ["self"], reads: ["external"], seconds: 0, expected: [.init(source: "self", isSelfWrite: false)]),
        ])
    private func contexts(scenario: WriteContextCase) {
        let writes = scenario.writes
        let reads = scenario.reads
        let seconds = scenario.seconds
        let expected = scenario.expected
        var registry = MarkdownSelfWriteRegistry(validityInterval: .seconds(5))
        for (index, source) in writes.enumerated() {
            registry.record(fileURL: url, source: source, at: now.advanced(by: .seconds(index)))
        }
        let results = reads.map { registry.context(fileURL: url, onDiskSource: $0, at: now.advanced(by: .seconds(seconds))) }
        #expect(results == expected)
    }

    @Test("writes sweep expired entries and retain the exact validity boundary", arguments: [false, true])
    func writeSweepsEntriesNoReaderWillEverExpire(atBoundary: Bool) {
        var registry = MarkdownSelfWriteRegistry(validityInterval: .seconds(5))
        let closedTab = URL(fileURLWithPath: "/tmp/awesomux-closed.md")
        registry.record(fileURL: closedTab, source: "big source", at: now)
        #expect(registry.entryCountForTesting == 1)

        let writeTime = now.advanced(by: .seconds(atBoundary ? 5 : 6))
        registry.record(fileURL: url, source: "other", at: writeTime)

        #expect(registry.entryCountForTesting == (atBoundary ? 2 : 1))
        if atBoundary {
            #expect(
                registry.context(fileURL: closedTab, onDiskSource: "big source", at: writeTime)
                    == MarkdownSelfWriteContext(source: "big source", isSelfWrite: true))
        }
    }
}
