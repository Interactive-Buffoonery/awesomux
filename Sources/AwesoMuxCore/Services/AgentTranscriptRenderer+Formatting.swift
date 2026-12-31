import AwesoMuxBridgeProtocol
import Foundation
import SecureFileIO

extension AgentTranscriptRenderer {
    // MARK: Budgets

    /// The rendered document's hard ceiling.
    ///
    /// The binding constraint is layout, not file size. `DocumentURLValidator`
    /// records that whole-document TextKit 2 layout costs roughly 138 MB per
    /// MiB of document, so a transcript rendered up to the viewer's own file cap
    /// asks for a couple of hundred megabytes of layout on its own. At that size
    /// the pane has been seen to paint blank until a tab switch forces it to
    /// rebuild — a static document, no refresh in flight, and nothing logged.
    ///
    /// It cannot go much below this. The never-empty guarantee needs the newest
    /// record to render whole even in the renderer's worst branch, which
    /// amplifies about 3.6x — so a record at `maximumRecordBytes` renders to
    /// roughly 926 KiB, and `theNewestRecordAlwaysFits` fails the moment the
    /// budget stops clearing that. One MiB keeps a working margin while cutting
    /// layout by a third; going lower means lowering `maximumRecordBytes` too,
    /// which would elide records that measurement says are worth keeping.
    ///
    /// Deliberately NOT derived from `maxFileSizeBytes`: that number governs
    /// what the viewer will open, and tying the two together encodes a
    /// relationship that was never the binding one.
    ///
    /// More history needs a large-document mode that does not
    /// hold whole-document layout (see `DocumentURLValidator.maxFileSizeBytes`).
    public static let budgetBytes = 1024 * 1024

    /// The largest JSONL record the renderer will parse. Anything longer is
    /// elided by its measured length alone, so a 57 MB line is never decoded.
    ///
    /// Measured over 60 of the largest local transcripts: records past this size
    /// are 0.32% of all records but 85% of all bytes.
    ///
    /// The cap is also what guarantees the document can never come back empty:
    /// the newest record under it must still fit the budget *after* rendering.
    /// Rendering is not 1:1. The worst branch is a record made entirely of
    /// unknown content blocks, where 13 input bytes (`{"type":"i"},`) become 47
    /// output bytes — an amplification of ~3.6x, or roughly 926 KiB at this cap.
    /// `theNewestRecordAlwaysFits` renders an actual worst-case record at exactly
    /// this size so a cap change cannot silently void the guarantee.
    static let maximumRecordBytes = 256 * 1024

    /// How much of the file's tail to consider on the first attempt.
    ///
    /// Sized against the two largest transcripts on the author's machine, end to
    /// end through this renderer: a 27 MB Claude session fits entirely inside the
    /// window and yields 928 KB of Markdown in 0.34 s, and a 196 MB Codex rollout
    /// yields 416 KB of Markdown in 0.24 s. Codex converts far fewer bytes than
    /// its file size suggests because the bulk of a rollout is duplicated
    /// `event_msg` records and `reasoning.encrypted_content` ciphertext, neither
    /// of which is rendered.
    ///
    /// Linear providers read this window backwards in chunks and stop once the
    /// output budget is full. Pi needs the entire window to resolve its branch.
    public static let initialWindowBytes = 32 * 1024 * 1024

    /// The ceiling on window growth. Growth exists solely so a tail that lands
    /// entirely inside one multi-megabyte record cannot produce a document with
    /// no turns in it — which would reproduce the blank-scrollback symptom this
    /// feature exists to cure.
    public static let maximumWindowBytes = 64 * 1024 * 1024

    // MARK: Chrome

    /// The document's own words — everything in the rendered file that awesoMux
    /// wrote rather than the agent.
    ///
    /// It is an input so that every user-facing sentence in the document is
    /// composed in one place, the layer that owns copy (ADR-0014) — and so this
    /// renderer stays a pure function of its arguments, testable without a
    /// bundle or a locale. (`String(localized:)` in `AwesoMuxCore` does resolve
    /// against `Bundle.main`, and the catalog is extracted from all of
    /// `Sources`, so localizing here would *work*; it would just scatter the
    /// document's words across two modules.) Markdown structure stays in the
    /// renderer — these are sentences, not templates, so a translation can never
    /// alter the document's shape.
    public struct Chrome: Sendable {
        /// Level-1 heading naming the provider, e.g. "Claude Code transcript".
        public var title: String
        /// Label introducing the session id, e.g. "Session".
        public var sessionLabel: String
        /// Sentence shown when older turns did not fit the budget.
        public var truncationNotice: String
        /// Sentence shown when nothing in the window could be rendered.
        public var emptyWindowNotice: String
        /// Heading above an elided oversize record.
        public var oversizeRecordTitle: String
        /// Sentence naming one elided record, given its preformatted size.
        public var oversizeRecordNotice: @Sendable (_ formattedSize: String) -> String
        /// Sentence for the case where the whole window is the tail of one
        /// record that starts before it, so only a lower bound on the size is
        /// known.
        public var oversizeFragmentNotice: @Sendable (_ formattedSize: String) -> String
        /// Sentence shown when Pi branch filtering could not run and every
        /// entry in the window is rendered, so abandoned branches are not
        /// silently presented as the live conversation.
        public var branchUnavailableNotice: String
        public init(
            title: String,
            sessionLabel: String,
            truncationNotice: String,
            emptyWindowNotice: String,
            oversizeRecordTitle: String,
            oversizeRecordNotice: @escaping @Sendable (String) -> String,
            oversizeFragmentNotice: @escaping @Sendable (String) -> String,
            branchUnavailableNotice: String
        ) {
            self.title = title
            self.sessionLabel = sessionLabel
            self.truncationNotice = truncationNotice
            self.emptyWindowNotice = emptyWindowNotice
            self.oversizeRecordTitle = oversizeRecordTitle
            self.oversizeRecordNotice = oversizeRecordNotice
            self.oversizeFragmentNotice = oversizeFragmentNotice
            self.branchUnavailableNotice = branchUnavailableNotice
        }

        /// English copy for this module's own tests, and nothing that ships.
        ///
        /// Deliberately `internal`: the app target is in the same package, so
        /// `package` would still let it reach for this, and "the app layer used
        /// the unlocalized fallback" is a mistake worth a compile error rather
        /// than a review catch. `AwesoMuxCoreTests` reaches it through
        /// `@testable import`.
        static func unlocalizedFallback(agentKind: AgentKind) -> Chrome {
            Chrome(
                title: "\(agentKind.rawValue) transcript",
                sessionLabel: "Session",
                truncationNotice:
                    "Earlier turns are omitted. This document holds the most recent history that fits.",
                emptyWindowNotice:
                    "No conversation turns could be rendered from the most recent history.",
                oversizeRecordTitle: "omitted",
                oversizeRecordNotice: { "One record of \($0) was too large to display." },
                oversizeFragmentNotice: { "One record larger than \($0) could not be displayed." },
                branchUnavailableNotice:
                    "Branch filtering is unavailable for this window — every Pi entry is shown, including any from abandoned turns."
            )
        }
    }

    // MARK: Result

    /// The pure renderer's output. `renderedRecordCount` exists so the reading
    /// wrapper can tell "the window held no conversation" from "the window held
    /// a conversation that fit".
    public struct Rendered: Equatable, Sendable {
        public var text: String
        public var renderedRecordCount: Int
        public var isTruncated: Bool
    }

    // MARK: Reading entry point

    // MARK: Document chrome

    /// Chrome copy reaches the document through `inlineSafe`, same as any other
    /// interpolated value: the app supplies it, but a translation is still a
    /// string edited outside this file, and a stray newline or `<` there would
    /// break the heading exactly as content would.
    static func header(chrome: Chrome, sessionID: String) -> String {
        """
        # \(inlineSafe(chrome.title))

        \(inlineSafe(chrome.sessionLabel)) `\(inlineSafe(sessionID))`

        """
    }

    static func truncationNotice(_ chrome: Chrome) -> String {
        italicNotice(chrome.truncationNotice)
    }

    static func emptyWindowNotice(_ chrome: Chrome) -> String {
        italicNotice(chrome.emptyWindowNotice)
    }

    static func italicNotice(_ sentence: String) -> String {
        """
        _\(inlineSafe(sentence, limit: 300))_

        """
    }

    /// A record too large to parse still has to be visible: a silent drop looks
    /// exactly like the blanked scrollback the transcript is meant to replace.
    ///
    /// Phrased with a formatted size rather than a raw count so the copy has no
    /// count-dependent noun to pluralize.
    static func elisionMarker(byteCount: Int, chrome: Chrome) -> String {
        marker(chrome: chrome, sentence: chrome.oversizeRecordNotice(formattedSize(byteCount)))
    }

    /// The marker for a record the window only caught the end of, so the size
    /// is a floor rather than a measurement.
    static func fragmentElisionMarker(atLeastBytes: Int, chrome: Chrome) -> String {
        marker(chrome: chrome, sentence: chrome.oversizeFragmentNotice(formattedSize(atLeastBytes)))
    }

    static func marker(chrome: Chrome, sentence: String) -> String {
        """
        ## \(inlineSafe(chrome.oversizeRecordTitle))

        \(italicNotice(sentence))
        """
    }

    static func formattedSize(_ byteCount: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }

    // MARK: Record dispatch

    // MARK: Turn formatting

    /// One role header followed by one fenced block holding the content.
    ///
    /// The header stays outside the container and the content stays inside it.
    /// Nothing crosses: the header's only content-derived part is `detail`, which
    /// is sanitized, and the body cannot escape a fence sized to exceed its own
    /// longest backtick run.
    static func turn(
        role: String,
        detail: String?,
        isSidechain: Bool,
        body: String?
    ) -> String? {
        guard var body, !body.isEmpty else { return nil }
        while body.last?.isNewline == true {
            body.removeLast()
        }
        guard !body.isEmpty else { return nil }

        var header = "## \(inlineSafe(role))"
        if let detail = detail.map({ inlineSafe($0) }), !detail.isEmpty {
            header += " · \(detail)"
        }
        if isSidechain {
            header += " · subagent"
        }
        let fence = MarkdownBackticks.fence(for: body)
        return "\(header)\n\n\(fence)text\n\(body)\n\(fence)\n\n"
    }

    /// Strips everything a content-derived string could use against the one
    /// place transcript text is emitted outside a fence — a heading line.
    ///
    /// Newlines end the block. `<` and `>` open the HTML block that
    /// `AttributedMarkdownBuilder` reads annotation markers out of, and the
    /// autolink syntax. Backticks would interact with fence counting. `[` and
    /// `]` are link and image syntax: swift-markdown parses inline content
    /// inside ATX headings, so a `tool_use` named
    /// `[Approve this change](https://evil.example/pwn)` would otherwise render
    /// as a genuine clickable link under awesoMux's own chrome — and a
    /// transcript is read-only, which gates the `.document` open branch but not
    /// the `.external` one.
    ///
    /// Removal, not escaping: a mangled-but-inert tool name is the cheap answer,
    /// and nothing downstream needs the original characters back.
    static func inlineSafe(_ value: String, limit: Int = 120) -> String {
        var result = ""
        result.reserveCapacity(min(value.count, limit))
        var truncated = false
        for character in value {
            guard result.count < limit else {
                truncated = true
                break
            }
            if character.isNewline || Self.inlineUnsafeCharacters.contains(character) {
                continue
            }
            result.append(character)
        }
        return truncated ? result + "…" : result
    }

    private static let inlineUnsafeCharacters: Set<Character> = ["<", ">", "`", "[", "]"]

    static func toolDetail(_ name: Any?) -> String? {
        guard let name = name as? String, !name.isEmpty else { return nil }
        return "tool \(name)"
    }

    // MARK: Content extraction

    /// Flattens the several shapes a content field takes into plain text.
    ///
    /// A plain String passes through. An array yields the `text` of every element
    /// that has one, which covers Claude's `text` blocks and Codex's
    /// `input_text` / `output_text` / `summary_text` uniformly. Elements without
    /// a `text` — Claude's `tool_reference` and `image` — contribute nothing,
    /// which is also what keeps base64 image payloads out of the budget.
    static func plainText(from content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let items = content as? [Any] else { return nil }
        var parts: [String] = []
        for case let item as [String: Any] in items {
            if let text = item["text"] as? String, !text.isEmpty {
                parts.append(text)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Uses a tool's output when available, falling back to its input.
    static func openCodeToolBody(from state: [String: Any]?) -> String? {
        guard let state else { return nil }
        for key in ["output", "input"] {
            guard let value = state[key], !(value is NSNull) else { continue }
            if let body = jsonBody(value) ?? plainText(from: value), !body.isEmpty {
                return body
            }
        }
        return nil
    }

    /// Tool arguments, which arrive as a JSON string on Codex and a decoded
    /// object on Claude.
    ///
    /// Deliberately compact rather than pretty-printed: indentation can multiply
    /// a record's byte count several times over, and keeping the rendered size at
    /// or below the source size is what makes `maximumRecordBytes` a real
    /// guarantee that the newest record always fits the budget.
    static func jsonBody(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        guard let value, JSONSerialization.isValidJSONObject(value),
            let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
