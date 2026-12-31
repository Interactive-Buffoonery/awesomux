// Sources/AwesoMuxCore/Markdown/AttributedMarkdownBuilder.swift
//
// Walks the swift-markdown AST into a flat [RenderedRun] sequence that preserves
// UTF-8 source ranges, enclosing-inline ranges, precise-mapping flags, and <mark> IDs.
//
// Design notes:
// - InlineHTML nodes (<mark>, </mark>, <!-- … -->) are consumed here; no run is emitted for them.
// - markID deferral: <mark> arms collection → runs are tracked → </mark> moves them to
//   pendingMarkRunIndices → <!-- USER COMMENT N: … --> stamps N onto those runs.
//   Two adjacent marks are handled correctly because pending is always cleared before the
//   next <mark> can open.
// - preciseMapping is computed as (text.utf8.count == sourceRange byte-length). Inline/fenced
//   code get the outer (backtick-inclusive) range so preciseMapping is always false for them.
//   Entity-bearing text (e.g. &amp; → &) is also imprecise by the same formula.

import Foundation
import Markdown

// MARK: - Builder entry point

public enum AttributedMarkdownBuilder {
    /// Diff lines emitted as individual runs before the rest of a fence is
    /// emitted as one code run. Twenty thousand is past any diff a person reads
    /// line by line and well under where per-run styling costs seconds.
    public static let maximumDiffFenceLines = 20_000

    /// Parse `source` and return a `RenderedDocument` whose runs are 1:1 with the
    /// rendered text (no markup strings, no badge characters).
    public static func build(_ source: String) -> RenderedDocument {
        let frontMatter = MarkdownFrontMatter.parse(source)
        var ctx = MarkdownBuildContext(
            source: source,
            mapper: SourceOffsetMapper(source: source),
            frontMatterRange: frontMatter?.fullRange
        )
        let document = Document(parsing: source)
        var first = true
        if let frontMatter, !frontMatter.metadataText.isEmpty {
            ctx.emitFrontMatter(frontMatter.metadataText)
            first = false
        }
        for block in document.children {
            if ctx.blockIsFrontMatter(block) { continue }
            // An own-line annotation marker is an HTMLBlock. Consume it BEFORE
            // the separator logic — it emits no runs, and emitting its "\n\n"
            // would stack a blank gap between its neighbors.
            if let html = block as? HTMLBlock, ctx.consumeAnnotationBlock(html) { continue }
            if !first { ctx.emitSeparator() }
            first = false
            ctx.visitBlock(block)
        }
        return RenderedDocument(
            source: source,
            runs: ctx.runs,
            annotations: ctx.finalizedAnnotations(),
            taskProgress: TaskProgress(done: ctx.completedTaskCount, total: ctx.taskCount)
        )
    }
}

// MARK: - Inline style accumulator

struct MarkdownInlineStyle {
    var bold: Bool = false
    var italic: Bool = false
    var strike: Bool = false
    var link: String?
}

// MARK: - Build context

struct MarkdownBuildContext {
    let source: String
    let mapper: SourceOffsetMapper
    let frontMatterRange: Range<Int>?
    var runs: [RenderedRun] = []
    var annotations: [PlanAnnotation] = []
    var annotationIndexByID: [String: Int] = [:]
    // Thread notes buffer until build end: a note may precede its annotation
    // in the file, and orphans (no matching id) stay hidden (contract).
    var threadNotes: [(id: String, note: PlanAnnotation.Note)] = []
    var completedTaskCount = 0
    var taskCount = 0

    // Per-document table serial: incremented for each Table node so the
    // attributed-string builder can group every run of one table.
    var tableSerial: Int = 0

    // Mark tracking:
    // openMarkRunIndices: indices of runs emitted since the last <mark> open.
    // pendingMarkRunIndices: run indices waiting to be stamped by the comment marker
    //   (populated when </mark> closes the block; consumed when the comment arrives).
    var openMarkRunIndices: [Int] = []
    var pendingMarkRunIndices: [Int] = []
    var isMarkOpen: Bool = false

    // MARK: Leaf emission

    mutating func emitFrontMatter(_ text: String) {
        runs.append(
            RenderedRun(
                text: text,
                style: .frontMatter,
                sourceRange: nil,
                enclosingRange: nil,
                preciseMapping: false
            ))
    }

    mutating func emitSeparator() {
        pendingMarkRunIndices = []
        runs.append(
            RenderedRun(
                text: "\n\n",
                style: .blockSeparator,
                sourceRange: nil,
                enclosingRange: nil,
                preciseMapping: false
            ))
    }

    /// Emit a leaf run. `source` is the byte range of the node itself; `enclosing` is
    /// the range of the top-level inline ancestor (the direct child of the block).
    /// For inline/fenced code the caller passes the outer node range so preciseMapping
    /// is correctly computed as false.
    mutating func emitLeaf(
        text: String,
        style: RunStyle,
        inline: MarkdownInlineStyle,
        source: Range<Int>?,
        enclosing: Range<Int>?
    ) {
        pendingMarkRunIndices = []
        let precise: Bool
        if let range = source {
            precise = text.utf8.count == (range.upperBound - range.lowerBound)
        } else {
            precise = false
        }
        var run = RenderedRun(
            text: text,
            style: style,
            bold: inline.bold,
            italic: inline.italic,
            strikethrough: inline.strike,
            linkDestination: inline.link,
            sourceRange: source,
            enclosingRange: enclosing ?? source,
            preciseMapping: precise,
            markID: nil
        )
        // If we're inside an open <mark>, record this run's index for later stamping.
        if isMarkOpen {
            let idx = runs.count
            openMarkRunIndices.append(idx)
            run.markID = nil  // will be stamped when comment arrives
        }
        runs.append(run)
    }

    /// The UTF-8 offset where a fenced block's body begins, when `body` sits
    /// verbatim in the source right after the opening fence line; nil when it
    /// does not (an indented fence, or a body swift-markdown normalized).
    func fenceBodyStart(blockRange: Range<Int>?, body: String) -> Int? {
        guard let blockRange else { return nil }
        let utf8 = source.utf8
        guard blockRange.upperBound <= utf8.count else { return nil }
        let blockStart = utf8.index(utf8.startIndex, offsetBy: blockRange.lowerBound)
        let blockEnd = utf8.index(utf8.startIndex, offsetBy: blockRange.upperBound)
        guard let newline = utf8[blockStart..<blockEnd].firstIndex(of: UInt8(ascii: "\n")) else { return nil }
        let bodyStart = utf8.index(after: newline)
        let bodyLength = body.utf8.count
        guard utf8.distance(from: bodyStart, to: blockEnd) >= bodyLength else { return nil }
        let bodyEnd = utf8.index(bodyStart, offsetBy: bodyLength)
        guard utf8[bodyStart..<bodyEnd].elementsEqual(body.utf8) else { return nil }
        return blockRange.lowerBound + utf8.distance(from: blockStart, to: bodyStart)
    }

    // MARK: InlineHTML handler

    mutating func handleInlineHTML(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()

        if lower.hasPrefix("</mark>") {
            // A stray close must not erase a pending span that is still
            // waiting for its comment marker.
            guard isMarkOpen else { return }
            pendingMarkRunIndices = openMarkRunIndices
            openMarkRunIndices = []
            isMarkOpen = false
        } else if lower.hasPrefix("<mark>") || lower.hasPrefix("<mark ") {
            // A new mark abandons any span still waiting for a comment so a
            // later marker cannot attach to it. Nested marks drop the outer runs.
            isMarkOpen = true
            openMarkRunIndices = []
            pendingMarkRunIndices = []
        } else if let marker = PlanAnnotationMarker.parse(trimmed) {
            consumeMarker(marker, forcedAnchor: nil)
        } else if let (number, note) = Self.parseCommentMarker(trimmed) {
            // Legacy markers have numeric IDs and no author field. Assume
            // user authorship when importing them.
            recordAnnotation(
                PlanAnnotation(
                    id: String(number),
                    author: .user,
                    payload: note,
                    anchor: pendingMarkRunIndices.isEmpty ? .document : .span,
                    isLegacy: true
                ))
        }
    }

    // MARK: Annotation markers

    /// Consume a parsed AMX marker. `forcedAnchor` is set by the block-level
    /// path: an own-line marker is document-level regardless of a `<mark>`
    /// pairing left pending by an earlier block, and must not consume it.
    mutating func consumeMarker(_ marker: PlanAnnotationMarker, forcedAnchor: PlanAnnotation.Anchor?) {
        switch marker {
        case .annotation(let annotation):
            let anchor = forcedAnchor ?? (pendingMarkRunIndices.isEmpty ? .document : .span)
            // Span intents cannot target the whole document; demote rather
            // than guess a target (contract).
            let intent: PlanAnnotationIntent =
                anchor == .document && annotation.intent != .comment
                ? .comment
                : annotation.intent
            recordAnnotation(
                PlanAnnotation(
                    id: annotation.id,
                    author: annotation.author,
                    intent: intent,
                    status: annotation.status,
                    payload: annotation.payload,
                    anchor: anchor
                ))
        case .note(let note):
            threadNotes.append((note.annotationID, PlanAnnotation.Note(author: note.author, payload: note.payload)))
        }
    }

    /// First-writer-wins on a duplicate id so a re-used id cannot steal the
    /// first annotation's controls or highlights.
    mutating func recordAnnotation(_ annotation: PlanAnnotation) {
        guard annotationIndexByID[annotation.id] == nil else {
            pendingMarkRunIndices = []
            return
        }
        annotationIndexByID[annotation.id] = annotations.count
        annotations.append(annotation)
        if annotation.anchor == .span {
            for idx in pendingMarkRunIndices {
                runs[idx].markID = annotation.id
            }
            pendingMarkRunIndices = []
        }
    }

    /// Handle an own-line annotation HTMLBlock. Returns true when every
    /// non-empty line parsed as an AMX marker (all consumed); false leaves the
    /// block to the ordinary visitor so arbitrary HTML keeps its old behavior.
    mutating func consumeAnnotationBlock(_ html: HTMLBlock) -> Bool {
        let lines = html.rawHTML
            .split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        let markers = lines.compactMap { PlanAnnotationMarker.parse($0) }
        guard markers.count == lines.count else { return false }
        for marker in markers {
            consumeMarker(marker, forcedAnchor: .document)
        }
        return true
    }

    /// Attach buffered thread notes to their annotations, in file order.
    func finalizedAnnotations() -> [PlanAnnotation] {
        guard !threadNotes.isEmpty else { return annotations }
        var result = annotations
        for (id, note) in threadNotes {
            guard let index = annotationIndexByID[id] else { continue }
            result[index].notes.append(note)
        }
        return result
    }

    static func parseCommentMarker(_ comment: String) -> (Int, String)? {
        guard comment.hasPrefix("<!--"), comment.hasSuffix("-->") else { return nil }
        let inner = comment.dropFirst(4).dropLast(3).trimmingCharacters(in: .whitespaces)
        guard inner.uppercased().hasPrefix("USER COMMENT") else { return nil }
        let after = inner.dropFirst("USER COMMENT".count).trimmingCharacters(in: .whitespaces)
        guard let colon = after.firstIndex(of: ":"),
            let number = Int(after[after.startIndex..<colon].trimmingCharacters(in: .whitespaces)),
            number > 0  // IDs are positive; reject "0"/"-3" so markID/comments keys stay sane.
        else { return nil }
        // CommentMarkerWriter escapes pipes as `\|` so a marker inside a table row
        // can't split the row. Inside a table GFM strips the escape before this
        // parser sees it; outside a table the raw comment still carries it — undo
        // it here so the displayed note matches what the user typed.
        let note = after[after.index(after: colon)...]
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\\|", with: "|")
        return (number, note)
    }
}
