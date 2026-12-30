import AwesoMuxBridgeProtocol
import AwesoMuxTestSupport
import Foundation
import SecureFileIO
import Testing

@testable import AwesoMuxCore

extension AgentTranscriptRendererTests {
    // MARK: - Reading a real transcript

    private func openTranscript(
        lines: [String],
        agentKind: AgentKind
    ) throws -> (AgentTranscript, TemporaryDirectory) {
        let directory = try TemporaryDirectory(prefix: "agent-transcript-render")
        let url = directory.url.appending(path: "\(Self.sessionID).jsonl")
        try Data(lines.joined(separator: "\n").utf8).write(to: url)
        let handle = try SecureFileReader.open(at: url)
        return (
            AgentTranscript(
                agentKind: agentKind,
                sessionID: Self.sessionID,
                handle: handle
            ),
            directory
        )
    }

    @Test("a record larger than the window ceiling still yields a non-empty document")
    func recordLargerThanTheCeilingIsNotABlankDocument() throws {
        // Codex's measured shape, at 1/1000 scale: a record no window up to the
        // ceiling can reach the start of, trailed by ignorable records. Before
        // the fragment marker this returned a document with zero turns in it —
        // the blanked scrollback the feature exists to cure, produced by the
        // feature itself.
        let giant = String(repeating: "G", count: 40_000)
        let ignorable = (0..<40).map {
            #"{"type":"attachment","seq":\#($0),"content":"..........."}"#
        }
        let (transcript, directory) = try openTranscript(
            lines: [
                #"{"type":"user","message":{"content":"an unreachable earlier turn"}}"#,
                #"{"type":"assistant","message":{"content":"\#(giant)"}}"#,
            ] + ignorable,
            agentKind: .claudeCode
        )
        defer { withExtendedLifetime(directory) {} }

        let text = try AgentTranscriptRenderer.render(
            transcript,
            chrome: .unlocalizedFallback(agentKind: .claudeCode),
            initialWindowBytes: 4096,
            maximumWindowBytes: 8192
        ).get()

        #expect(!text.contains("No conversation turns could be rendered"))
        #expect(text.contains("## omitted"))
        #expect(text.contains("could not be displayed"))
        #expect(text.contains("Earlier turns are omitted"))
        #expect(!text.contains("GGGGGGGGGG"))
    }

    @Test(
        "window bounds clamp without losing the transcript",
        arguments: [
            (0, 0, 1, 1), (0, 64, 1, 64), (-5, -1, 1, 1),
            (100, 10, 10, 10), (32, 64, 32, 64),
        ])
    func zeroWindowIsClamped(initial: Int, maximum: Int, clampedInitial: Int, clampedMaximum: Int) throws {
        let bounds = AgentTranscriptRenderer.clampedWindowBounds(initial: initial, ceiling: maximum)
        #expect(bounds == (clampedInitial, clampedMaximum))
        let (transcript, directory) = try openTranscript(
            lines: [#"{"type":"user","message":{"content":"the only turn"}}"#],
            agentKind: .claudeCode
        )
        defer { withExtendedLifetime(directory) {} }

        // `0 * 4 == 0`, so an unclamped window never grows and `readSuffix(0)`
        // never renders anything: the loop's exit condition is unreachable.
        // Both bounds are public and defaulted, so both have to be clamped.
        let grown = try AgentTranscriptRenderer.render(
            transcript,
            chrome: .unlocalizedFallback(agentKind: .claudeCode),
            initialWindowBytes: 0
        ).get()
        #expect(grown.contains("the only turn"))

        let pinned = try AgentTranscriptRenderer.render(
            transcript,
            chrome: .unlocalizedFallback(agentKind: .claudeCode),
            initialWindowBytes: initial,
            maximumWindowBytes: maximum
        ).get()
        #expect(pinned.contains("# Claude Code transcript"))
    }

    @Test("rotation keeps content without a false omission notice", arguments: [false, true])
    func rotationBelowTheWindowStartStillRenders(truncateInPlace: Bool) throws {
        let lines =
            truncateInPlace
            ? [
                #"{"type":"user","message":{"content":"first turn"}}"#,
                #"{"type":"assistant","message":{"content":"second turn"}}"#,
            ]
            : [#"{"type":"user","message":{"content":"\#(String(repeating: "o", count: 8000))"}}"#]
        let (transcript, directory) = try openTranscript(lines: lines, agentKind: .claudeCode)
        defer { withExtendedLifetime(directory) {} }
        let writeHandle = try FileHandle(forWritingTo: transcript.handle.resolvedURL)
        if truncateInPlace {
            try writeHandle.truncate(atOffset: UInt64(lines[0].utf8.count))
        } else {
            try writeHandle.truncate(atOffset: 0)
            try writeHandle.write(contentsOf: Data(#"{"type":"user","message":{"content":"the rotated-in turn"}}"#.utf8))
        }
        try writeHandle.close()
        let text: String
        if truncateInPlace {
            text = try AgentTranscriptRenderer.render(transcript, chrome: .unlocalizedFallback(agentKind: .claudeCode)).get()
        } else {
            text = try AgentTranscriptRenderer.render(
                transcript, chrome: .unlocalizedFallback(agentKind: .claudeCode),
                initialWindowBytes: 4096, maximumWindowBytes: 4096
            ).get()
        }
        #expect(text.contains(truncateInPlace ? "first turn" : "the rotated-in turn"))
        #expect(!text.contains("No conversation turns could be rendered"))
        #expect(!text.contains("Earlier turns are omitted"))
    }

    /// `Data.split` omits empty subsequences, so a window landing exactly after
    /// a newline yields a COMPLETE first record. Dropping it lost a renderable
    /// turn and then reported its size as an oversize record that "could not be
    /// displayed" — a small whole record described as too big (review finding).
    @Test("a window landing exactly on a record boundary keeps its first record")
    func windowOnARecordBoundaryKeepsTheFirstRecord() throws {
        let last = #"{"type":"assistant","message":{"content":"the boundary turn"}}"#
        let (transcript, directory) = try openTranscript(
            lines: [#"{"type":"user","message":{"content":"an earlier turn"}}"#, last],
            agentKind: .claudeCode
        )
        defer { withExtendedLifetime(directory) {} }

        // Exactly the last record, so the byte before the window is its `\n`.
        let window = last.utf8.count
        let text = try AgentTranscriptRenderer.render(
            transcript,
            chrome: .unlocalizedFallback(agentKind: .claudeCode),
            initialWindowBytes: window,
            maximumWindowBytes: window
        ).get()

        #expect(text.contains("the boundary turn"))
        #expect(!text.contains("could not be displayed"), "a whole record is not an oversize one")
        #expect(!text.contains("No conversation turns could be rendered"))
        // Earlier turns genuinely were omitted; that notice is still correct.
        #expect(text.contains("Earlier turns are omitted"))
        #expect(!text.contains("an earlier turn"))
    }

    @Test("an unsupported agent kind is refused rather than rendered as either format")
    func unsupportedAgentKindIsRefused() throws {
        let (transcript, directory) = try openTranscript(
            lines: [#"{"type":"user","message":{"content":"x"}}"#],
            agentKind: .grok
        )
        defer { withExtendedLifetime(directory) {} }

        #expect(
            AgentTranscriptRenderer.render(transcript, chrome: .unlocalizedFallback(agentKind: .grok))
                == .failure(.unsupportedAgent(.grok)))
    }
}
