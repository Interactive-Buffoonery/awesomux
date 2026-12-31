import Foundation
import Markdown

extension PlanAnnotationWriter {
    // MARK: - Located markers

    enum MarkerKind {
        case amx(PlanAnnotationMarker)
        case legacy(number: Int, note: String)
    }

    /// One parser-visible marker and its UTF-8 byte range in the source.
    struct LocatedMarker {
        let byteRange: Range<Int>
        let kind: MarkerKind
    }

    /// Every marker the parser would see, in document order.
    static func locatedMarkers(in source: String) -> [LocatedMarker] {
        let mapper = SourceOffsetMapper(source: source)
        let document = Document(parsing: source)
        let sourceByteCount = source.utf8.count
        var result: [LocatedMarker] = []
        var sourceBytes: [UInt8]?

        func record(text: String, range: Range<Int>) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if let marker = PlanAnnotationMarker.parse(trimmed) {
                result.append(LocatedMarker(byteRange: range, kind: .amx(marker)))
            } else if let (number, note) = parseLegacy(trimmed) {
                result.append(LocatedMarker(byteRange: range, kind: .legacy(number: number, note: note)))
            }
        }

        // An HTMLBlock's rawHTML drops container prefixes (a blockquote's
        // "> "), so byte positions come from re-finding the comment on each
        // SOURCE line the block spans, not from walking rawHTML offsets.
        func recordBlockLines(_ block: HTMLBlock) {
            guard let blockRange = block.range else { return }
            for lineNumber in blockRange.lowerBound.line...blockRange.upperBound.line {
                guard let lineStart = mapper.utf8Offset(forLine: lineNumber, column: 1) else { continue }
                let lineEnd =
                    mapper.utf8Offset(forLine: lineNumber + 1, column: 1).map { $0 - 1 }
                    ?? sourceByteCount
                if sourceBytes == nil { sourceBytes = Array(source.utf8) }
                guard let sourceBytes, let lineText = String(validating: sourceBytes[lineStart..<lineEnd], as: UTF8.self),
                    let opening = lineText.range(of: "<!--"),
                    let closing = lineText.range(of: "-->", options: .backwards),
                    opening.lowerBound < closing.upperBound
                else { continue }
                let comment = String(lineText[opening.lowerBound..<closing.upperBound])
                let start = lineStart + lineText[..<opening.lowerBound].utf8.count
                record(text: comment, range: start..<(start + comment.utf8.count))
            }
        }

        func visit(_ node: any Markup) {
            if let inline = node as? InlineHTML {
                if let range = mapper.byteRange(of: inline) {
                    record(text: inline.rawHTML, range: range)
                }
                return
            }
            if let block = node as? HTMLBlock {
                recordBlockLines(block)
                return
            }
            if node is CodeBlock || node is InlineCode { return }
            for child in node.children { visit(child) }
        }

        visit(document)
        return result.sorted { $0.byteRange.lowerBound < $1.byteRange.lowerBound }
    }

    // MARK: - Queries

    /// Every annotation id in `source` (AMX and legacy), for collision-free
    /// id generation.
    public static func existingIDs(in source: String) -> Set<String> {
        existingIDs(in: locatedMarkers(in: source))
    }

    /// Overload for callers that already paid for a `locatedMarkers` parse —
    /// each `locatedMarkers` call re-parses the whole document.
    static func existingIDs(in markers: [LocatedMarker]) -> Set<String> {
        var ids: Set<String> = []
        for marker in markers {
            switch marker.kind {
            case .amx(.annotation(let annotation)): ids.insert(annotation.id)
            case .legacy(let number, _): ids.insert(String(number))
            case .amx(.note): break
            }
        }
        return ids
    }

    // MARK: - Marker resolution helpers

    struct ResolvedAnnotation {
        let byteRange: Range<Int>
        let annotation: PlanAnnotationMarker.Annotation
        let kind: MarkerKind
    }

    static func annotationOccurrences(
        id: String,
        in markers: [LocatedMarker]
    ) -> [ResolvedAnnotation] {
        markers.compactMap { marker in
            switch marker.kind {
            case .amx(.annotation(let annotation)) where annotation.id == id:
                return ResolvedAnnotation(byteRange: marker.byteRange, annotation: annotation, kind: marker.kind)
            case .legacy(let number, let note) where String(number) == id:
                return ResolvedAnnotation(
                    byteRange: marker.byteRange,
                    annotation: .init(id: id, author: .user, payload: note),
                    kind: marker.kind
                )
            default:
                return nil
            }
        }
    }

    static func uniqueAnnotation(
        id: String,
        in markers: [LocatedMarker]
    ) -> ResolvedAnnotation? {
        let occurrences = annotationOccurrences(id: id, in: markers)
        guard occurrences.count == 1 else { return nil }
        return occurrences[0]
    }

    private static func parseLegacy(_ comment: String) -> (Int, String)? {
        guard comment.hasPrefix("<!--"), comment.hasSuffix("-->") else { return nil }
        let inner = comment.dropFirst(4).dropLast(3).trimmingCharacters(in: .whitespaces)
        guard inner.uppercased().hasPrefix("USER COMMENT") else { return nil }
        let after = inner.dropFirst("USER COMMENT".count).trimmingCharacters(in: .whitespaces)
        guard let colon = after.firstIndex(of: ":"),
            let number = Int(after[after.startIndex..<colon].trimmingCharacters(in: .whitespaces)),
            number > 0
        else { return nil }
        let note = after[after.index(after: colon)...]
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\\|", with: "|")
        return (number, note)
    }
}
