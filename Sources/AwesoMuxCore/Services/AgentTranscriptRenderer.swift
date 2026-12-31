import AwesoMuxBridgeProtocol
import Foundation
import SecureFileIO

// MARK: - Renderer

/// Turns an agent's JSONL transcript into a bounded Markdown document.
///
/// Two things shape every decision here.
///
/// **The byte budget is the feature.** `DocumentURLValidator.maxFileSizeBytes`
/// *rejects* an oversize document rather than truncating it, so a renderer that
/// overshoots shows the user an error where the transcript should be. Real
/// transcripts run to 27 MB (Claude) and 196 MB (Codex), and a single JSONL
/// record has been measured at 57,361,962 bytes, so the budget is enforced
/// *during* accumulation. Nothing here ever materializes a record it has not
/// first measured.
///
/// **The output is plain text in fences, not rich Markdown.** The document is
/// "what the terminal would have shown", and transcript content is untrusted
/// prose that routinely contains its own code fences and literal
/// `<!-- USER COMMENT n: -->` markers — which `AttributedMarkdownBuilder` parses
/// as real annotations. Every piece of transcript content therefore goes inside
/// a fence sized to contain it, and nothing content-derived reaches the document
/// outside a fence without passing through `inlineSafe(_:)` first.
public enum AgentTranscriptRenderer {

    /// Reads the tail of an open transcript and renders it.
    ///
    /// - Parameters:
    ///   - transcript: An open, validated handle from `AgentTranscriptImporter`.
    ///   - chrome: Localized copy for everything awesoMux writes into the
    ///     document. Required, not defaulted — see `Chrome`.
    ///   - budgetBytes: The rendered document's ceiling in UTF-8 bytes.
    /// - Returns: The Markdown document, or why it could not be read.
    public static func render(
        _ transcript: AgentTranscript,
        chrome: Chrome,
        budgetBytes: Int = budgetBytes,
        initialWindowBytes: Int = initialWindowBytes,
        maximumWindowBytes: Int = maximumWindowBytes
    ) -> Result<String, AgentTranscriptUnavailable> {
        guard let provider = AgentTranscriptImporter.Provider(agentKind: transcript.agentKind) else {
            return .failure(.unsupportedAgent(transcript.agentKind))
        }

        let fileSize = Int(clamping: transcript.handle.size)
        let bounds = clampedWindowBounds(initial: initialWindowBytes, ceiling: maximumWindowBytes)
        let ceiling = bounds.ceiling
        var window = bounds.initial
        while true {
            let exhausted = window >= fileSize || window >= ceiling
            let rendered: Rendered
            do {
                if provider != .piAgent,
                    let reverse = try renderReverseWindow(
                        transcript, provider: provider, chrome: chrome,
                        window: (bytes: window, isFinal: exhausted), budgetBytes: budgetBytes
                    )
                {
                    rendered = reverse
                } else {
                    let tail = try transcript.handle.readSuffix(maximumBytes: window)
                    rendered = render(
                        jsonlTail: tail.data, provider: provider, chrome: chrome,
                        sessionID: transcript.sessionID,
                        window: .init(
                            hasEarlierBytes: tail.startOffset > 0,
                            startsOnRecordBoundary: tail.precedingByte == UInt8(ascii: "\n"),
                            isFinalWindow: exhausted, budgetBytes: budgetBytes)
                    )
                }
            } catch {
                return .failure(.unreadable(error))
            }
            if rendered.renderedRecordCount > 0 || exhausted {
                return .success(rendered.text)
            }
            window = window > ceiling / 4 ? ceiling : window * 4
        }
    }

    private static func renderReverseWindow(
        _ transcript: AgentTranscript,
        provider: AgentTranscriptImporter.Provider,
        chrome: Chrome,
        window: (bytes: Int, isFinal: Bool),
        budgetBytes: Int
    ) throws(SecureFileReadError) -> Rendered? {
        let handle = transcript.handle
        let end = handle.readableSize
        let start = end > UInt64(window.bytes) ? end - UInt64(window.bytes) : 0
        var dropsLeadingFragment = false
        if start > 0 {
            let boundary = try handle.readRange((start - 1)..<(start + 1))
            guard boundary.count == 2 else { return nil }
            dropsLeadingFragment = boundary.first != UInt8(ascii: "\n")
            // The fixed renderer drops its first nonempty line when the cut
            // lands on the newline ending a partial record. Preserve that case.
            if dropsLeadingFragment, boundary.last == UInt8(ascii: "\n") { return nil }
        }

        var records = ReverseRecords(handle: handle, start: start, end: end, dropsLeadingFragment: dropsLeadingFragment)
        var output = JSONLOutput(
            chrome: chrome, sessionID: transcript.sessionID, budgetBytes: budgetBytes,
            hasEarlierBytes: start > 0)
        while let record = try records.next() {
            let chunk: String? =
                if let data = record.data {
                    renderRecord(data, provider: provider)
                } else {
                    elisionMarker(byteCount: record.count, chrome: chrome)
                }
            if let chunk, !output.append(chunk) {
                // The fixed pass can still report the omitted leading fragment
                // when the first renderable record exceeds a custom budget.
                if window.isFinal, dropsLeadingFragment, output.isEmpty { return nil }
                break
            }
        }

        // Re-anchor through the fixed reader if the file shrank during the walk.
        guard !records.readShort, handle.readableSize >= end else { return nil }
        return output.finish(droppedFragmentBytes: window.isFinal ? records.droppedFragmentBytes : nil)
    }

    /// Assistant reads use one bounded window, independent of viewer budgets.
    public static func renderContext(
        _ transcript: AgentTranscript,
        chrome: Chrome,
        budgetBytes: Int = 24 * 1024
    ) -> Result<Rendered, AgentTranscriptUnavailable> {
        guard let provider = AgentTranscriptImporter.Provider(agentKind: transcript.agentKind) else {
            return .failure(.unsupportedAgent(transcript.agentKind))
        }
        do {
            let tail = try transcript.handle.readSuffix(maximumBytes: 512 * 1024)
            return .success(
                render(
                    jsonlTail: tail.data, provider: provider, chrome: chrome,
                    sessionID: transcript.sessionID,
                    window: .init(
                        hasEarlierBytes: tail.startOffset > 0,
                        startsOnRecordBoundary: tail.precedingByte == UInt8(ascii: "\n"),
                        isFinalWindow: true, budgetBytes: budgetBytes)
                ))
        } catch {
            return .failure(.unreadable(error))
        }
    }

    // MARK: Pure render

    struct RenderWindow {
        let hasEarlierBytes: Bool
        /// Only meaningful when the window has earlier bytes.
        var startsOnRecordBoundary = false
        /// When the reader cannot widen the window, report dropped records even if none rendered.
        let isFinalWindow: Bool
        let budgetBytes: Int
    }

    /// Renders the newest turns in `jsonlTail` that fit inside `window.budgetBytes`.
    ///
    /// Pure and synchronous: no I/O, no actor, no clock. Records are walked
    /// newest-first and the accumulated result is reversed at the end, so the
    /// window is "as much recent history as fits" rather than a turn count — and
    /// so a full budget truncates at the *start* of the document, on a whole
    /// record boundary, never mid-turn at the end.
    static func render(
        jsonlTail: Data,
        provider: AgentTranscriptImporter.Provider,
        chrome: Chrome,
        sessionID: String,
        window: RenderWindow
    ) -> Rendered {
        var lines = jsonlTail.split(separator: UInt8(ascii: "\n"))
        // A window that starts mid-file usually starts mid-record, so its first
        // line is a fragment and is dropped. `window.startsOnRecordBoundary` is the
        // reader's one-byte answer to "did it, though": `Data.split` omits
        // empty subsequences, so a window landing exactly after a newline
        // yields a COMPLETE first record, and dropping it would both lose a
        // renderable turn and report its size as an oversize record that could
        // not be displayed. One extra `pread` is cheaper than that lie.
        // The fragment's length is kept because it is the only evidence left of
        // a record the window could not contain.
        var droppedFragmentBytes: Int?
        if window.hasEarlierBytes, !window.startsOnRecordBoundary, !lines.isEmpty {
            droppedFragmentBytes = lines.removeFirst().count
        }

        let piBranch = provider == .piAgent ? piBranchIndex(in: lines) : nil
        // Without any Pi entry ids, show the window with a notice that branch
        // membership could not be established.
        var output = JSONLOutput(
            chrome: chrome, sessionID: sessionID, budgetBytes: window.budgetBytes,
            hasEarlierBytes: window.hasEarlierBytes, branchUnavailable: provider == .piAgent && piBranch == nil
        )
        for index in lines.indices.reversed() {
            let line = lines[index]
            let chunk: String
            if line.count > maximumRecordBytes {
                // Oversize records are measured before Pi's branch filter,
                // since they were too large to include in the branch index.
                chunk = elisionMarker(byteCount: line.count, chrome: chrome)
            } else {
                if let piBranch, !piBranch.isActiveBranchLine(at: index) {
                    continue
                }
                guard let rendered = renderRecord(Data(line), provider: provider) else {
                    continue
                }
                chunk = rendered
            }
            if !output.append(chunk) { break }
        }
        return output.finish(droppedFragmentBytes: window.isFinalWindow ? droppedFragmentBytes : nil)
    }

    private static func renderRecord(
        _ data: Data,
        provider: AgentTranscriptImporter.Provider
    ) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
            let record = object as? [String: Any],
            let type = record["type"] as? String
        else { return nil }

        switch provider {
        case .claudeCode: return renderClaudeRecord(record, type: type)
        case .codex: return renderCodexRecord(record, type: type)
        case .piAgent: return renderPiRecord(record, type: type)
        case .antigravity: return renderAntigravityRecord(record, type: type)
        }
    }

    // MARK: Claude Code

    /// Claude's conversation lives entirely under the top-level `user` and
    /// `assistant` types. Everything else — `attachment` (the most common type
    /// by far), `ai-title`, `queue-operation`, `worktree-state`, and whatever the
    /// next CLI release adds — is skipped rather than switched over, because a
    /// closed switch breaks on a type nobody has seen yet.
    private static func renderClaudeRecord(_ record: [String: Any], type: String) -> String? {
        guard type == "user" || type == "assistant" else { return nil }
        guard let message = record["message"] as? [String: Any] else { return nil }
        // `isSidechain` is true, false, *or* null; only an explicit true marks an
        // inlined subagent turn.
        let isSidechain = (record["isSidechain"] as? Bool) == true

        // `content` is a plain String on ordinary user turns and an array of
        // blocks otherwise. Both shapes occur in the same session, which is why
        // this reads `Any` instead of decoding a typed model that would throw on
        // half of a real transcript.
        if let text = message["content"] as? String {
            return turn(role: type, detail: nil, isSidechain: isSidechain, body: text)
        }
        guard let blocks = message["content"] as? [Any] else { return nil }

        return renderClaudeBlocks(blocks, type: type, isSidechain: isSidechain)
    }

    private static func renderClaudeBlocks(_ blocks: [Any], type: String, isSidechain: Bool) -> String? {
        var chunks: [String] = []
        for case let block as [String: Any] in blocks {
            guard let kind = block["type"] as? String else { continue }
            let chunk: String?
            switch kind {
            case "text":
                chunk = turn(
                    role: type,
                    detail: nil,
                    isSidechain: isSidechain,
                    body: block["text"] as? String
                )
            case "thinking":
                chunk = turn(
                    role: type,
                    detail: "thinking",
                    isSidechain: isSidechain,
                    body: block["thinking"] as? String
                )
            case "tool_use":
                chunk = turn(
                    role: type,
                    detail: toolDetail(block["name"]),
                    isSidechain: isSidechain,
                    body: jsonBody(block["input"])
                )
            case "tool_result":
                chunk = turn(
                    role: "tool result",
                    detail: nil,
                    isSidechain: isSidechain,
                    body: plainText(from: block["content"])
                )
            default:
                // Unlike an unknown *record*, an unknown block sits inside a turn
                // that is otherwise being shown, so a silent drop would make the
                // turn misrepresent itself. `image` blocks land here, which also
                // keeps their base64 payload out of the budget.
                chunk = turn(
                    role: type,
                    detail: kind,
                    isSidechain: isSidechain,
                    body: "(not rendered)"
                )
            }
            if let chunk { chunks.append(chunk) }
        }
        return chunks.isEmpty ? nil : chunks.joined()
    }
}
