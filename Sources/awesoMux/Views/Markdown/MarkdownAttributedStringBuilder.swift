import AppKit
import AwesoMuxCore
import DesignSystem
// Only the type: a full `import SwiftUI` shadows Core's `TableColumnAlignment`.
import struct SwiftUI.Color

// MARK: - Attribute keys

extension NSAttributedString.Key {
    /// The comment marker ID for runs inside `<mark>...</mark>`.
    static let markID = NSAttributedString.Key("awesomux.markID")

    /// Present on table-cell content runs so `CommentBadgeOverlay` can draw
    /// borders and expose cell accessibility elements.
    static let tableCellGrid = NSAttributedString.Key("awesomux.tableCellGrid")

    /// Present on added/removed diff lines, valued with the palette `NSColor`
    /// the `CommentBadgeOverlay` washes across the full row. A run background
    /// attribute would stop at the last glyph; a diff row reads as a row only
    /// when the tint spans the whole line.
    static let diffLineTint = NSAttributedString.Key("awesomux.diffLineTint")

    /// Present on every run of a branch-changes file heading; value is the
    /// section key from `BranchDiffSectionIndex`. The overlay draws the chevron
    /// and counts at this range and toggles the fold on click.
    static let diffSectionKey = NSAttributedString.Key("awesomux.diffSectionKey")
    /// Present on hunk-header runs; the overlay draws a hairline above the row.
    static let diffHunkRule = NSAttributedString.Key("awesomux.diffHunkRule")
}

/// Identifies which table cell a character range belongs to, for the border pass.
/// Hashable because it rides NSAttributedString as an attribute value — the
/// storage's run coalescing calls ObjC `-hash` on it, and an Equatable-only
/// Swift box degrades that to a constant hash (severe-performance warning).
struct TableCellGrid: Hashable {
    let table: Int
    let row: Int
    let column: Int
    let isHeader: Bool
}

// MARK: - MarkdownAttributedStringBuilder

/// Pure converter from `RenderedDocument` → `NSAttributedString`.
///
/// ## INVARIANT
/// `attr.string == doc.runs.map(\.text).joined()`
///
/// No characters are inserted beyond `run.text` — badge decorations live in
/// `CommentBadgeOverlay`, and highlights are attribute-only mutations.
///
/// ## Custom attribute keys
/// - `.markID` (Int): present only on runs with a non-nil `run.markID`. Value
///   matches the N in `<!-- USER COMMENT N: … -->`.
///
/// Source mapping (selection spans, scroll anchors) works directly off
/// `RenderedDocument.runs` via `SelectionSourceMapping` — no per-character
/// source attribute is stored here.
enum MarkdownAttributedStringBuilder {
    /// Leading space reserved on section headings for the fold chevron.
    static let sectionHeadingGutter: CGFloat = 18
    /// Trailing space reserved on section headings so a long path wraps before
    /// the counts badge instead of running under it. Wide enough for
    /// "+99999 −99999" in the badge font plus padding.
    static let sectionHeadingTrailingReserve: CGFloat = 104

    private static let bareRelativeMarkdownPathRegex: NSRegularExpression? = {
        let escapedExtensions = DocumentURLValidator.allowedExtensions
            .sorted()
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
        let pathSegment = #"[A-Za-z0-9_+@%.-]+"#
        let pattern =
            #"(?<![A-Za-z0-9_./~%-])(?:(?:\.{1,2})/)*"#
            + pathSegment
            + #"(?:/"#
            + pathSegment
            + #")*\.("#
            + escapedExtensions
            + #")(?:#[A-Za-z0-9._~!$&'()*+,;=:@/?%-]+)?(?=$|[^A-Za-z0-9_+@%./-]|\.(?=$|\s|[\])}>\"']))"#
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Derive a legible body text color from the terminal background color.
    ///
    /// `GhosttyRuntime` exposes the terminal background but not the configured
    /// foreground. Use the same 0.18 luminance threshold as `AwColor` and
    /// `HighlightContrast` so text and highlight contrast agree.
    static func textColor(forTerminalBackground background: NSColor) -> NSColor {
        // Normalize to sRGB so component access doesn't throw on pattern/catalog colors.
        let srgb =
            background.usingColorSpace(.sRGB)
            ?? NSColor(
                srgbRed: 0x1e / 255, green: 0x1e / 255, blue: 0x2e / 255, alpha: 1
            )
        let luminance = relativeLuminance(srgb)
        if luminance < 0.18 {
            return NSColor(srgbRed: 0.80, green: 0.84, blue: 0.96, alpha: 1)
        } else {
            return NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 1)
        }
    }

    /// Heading run index → section key, for the runs of `doc` (which may be a
    /// folded copy of the document the index was built on).
    private static func sectionKeysByRun(in doc: RenderedDocument, index: BranchDiffSectionIndex) -> [Int: String] {
        var out: [Int: String] = [:]
        var occurrences: [String: Int] = [:]
        // Membership only, resolved once: `index.section(key:)` per heading was
        // a linear scan, so a diff with thousands of files paid O(n²) on the
        // main thread per rebuild.
        let known = Set(index.keys)
        for heading in BranchDiffSectionIndex.headingSpans(in: doc.runs) {
            let text = BranchDiffSectionIndex.keyText(headingRuns: doc.runs[heading])
            let occurrence = occurrences[text, default: 0]
            occurrences[text] = occurrence + 1
            let key = BranchDiffSectionIndex.key(keyText: text, occurrence: occurrence)
            guard known.contains(key) else { continue }
            for runIndex in heading { out[runIndex] = key }
        }
        return out
    }

    static func attributedString(
        for doc: RenderedDocument,
        textColor: NSColor? = nil,
        terminalBackground: NSColor? = nil,
        relativeLinkBaseURL: URL? = nil,
        /// When set, schemeless Markdown destinations resolve against this
        /// remote snapshot identity (remote dirname), not `relativeLinkBaseURL`.
        /// Absolute `file://` document links stay plain text so a remote body
        /// cannot open local files.
        remoteDocumentLinkIdentity: ResourceIdentity? = nil,
        allowsDocumentLinks: Bool = true,
        sectionIndex: BranchDiffSectionIndex? = nil
    ) -> NSAttributedString {
        // Pre-join so the backing storage allocates once; appending one
        // attributed substring per run is noticeably expensive on long documents.
        let fullText = doc.runs.map(\.text).joined()
        let result = NSMutableAttributedString(string: fullText)
        let links = LinkContext(
            allowsDocumentLinks: allowsDocumentLinks, relativeLinkBaseURL: relativeLinkBaseURL,
            remoteDocumentLinkIdentity: remoteDocumentLinkIdentity)
        let diffPalette = DiffPalette(terminalBackground: terminalBackground)
        let keyForRun = sectionIndex.map { sectionKeysByRun(in: doc, index: $0) } ?? [:]

        var location = 0
        for (runIndex, run) in doc.runs.enumerated() {
            // NSRange is UTF-16-based; use the NSString length, not Character count.
            let length = (run.text as NSString).length
            guard length > 0 else { continue }
            let range = NSRange(location: location, length: length)
            defer { location += length }

            result.addAttribute(.font, value: font(for: run), range: range)
            if let key = keyForRun[runIndex] {
                result.addAttribute(.diffSectionKey, value: key as NSString, range: range)
                result.addAttribute(.paragraphStyle, value: sectionHeadingParagraphStyle, range: range)
            }
            if case .diffLine(.hunk) = run.style {
                result.addAttribute(.diffHunkRule, value: NSNumber(value: true), range: range)
            }
            if case .diffLine(let kind) = run.style {
                result.addAttribute(.paragraphStyle, value: diffLineParagraphStyle, range: range)
                // Layout attributes, so outside the color guard below: the
                // overlay reads the tint to place row washes whether or not a
                // text color was supplied.
                if let tint = diffPalette.tint(kind) {
                    result.addAttribute(.diffLineTint, value: tint, range: range)
                }
            }

            applyForeground(to: result, range: range, run: run, textColor: textColor, diffPalette: diffPalette)

            if let markID = run.markID {
                result.addAttribute(.markID, value: markID, range: range)
            }
            if run.strikethrough {
                result.addAttribute(
                    .strikethroughStyle,
                    value: NSUnderlineStyle.single.rawValue, range: range)
            }
            applyLinks(to: result, range: range, run: run, links: links)
        }
        applyTableLayout(result, doc: doc)
        return result
    }

    private static func applyForeground(
        to result: NSMutableAttributedString, range: NSRange, run: RenderedRun, textColor: NSColor?, diffPalette: DiffPalette
    ) {
        // Contrast against the terminal surface, not app chrome; inline code
        // and front matter are dimmed while staying legible.
        if let foreground = textColor {
            switch run.style {
            case .frontMatter:
                result.addAttribute(.foregroundColor, value: foreground.withAlphaComponent(0.62), range: range)
            case .code:
                result.addAttribute(.foregroundColor, value: foreground.withAlphaComponent(0.85), range: range)
            case .diffLine(let kind):
                result.addAttribute(
                    .foregroundColor, value: diffLineColor(kind, textColor: foreground, palette: diffPalette),
                    range: range)
                if let tint = diffPalette.tint(kind) {
                    // The sign in the gutter keeps the full hue so the row
                    // still reads without color vision or the tint. One
                    // UTF-16 unit: an added/removed line starts with ASCII.
                    result.addAttribute(
                        .foregroundColor, value: tint, range: NSRange(location: range.location, length: 1))
                }
            default:
                if run.monospaced {
                    result.addAttribute(.foregroundColor, value: foreground.withAlphaComponent(0.85), range: range)
                } else {
                    result.addAttribute(.foregroundColor, value: foreground, range: range)
                }
            }
        }
    }
}

extension MarkdownAttributedStringBuilder {
    private struct LinkContext {
        let allowsDocumentLinks: Bool
        let relativeLinkBaseURL: URL?
        let remoteDocumentLinkIdentity: ResourceIdentity?
    }

    private static func applyLinks(
        to result: NSMutableAttributedString, range: NSRange, run: RenderedRun, links: LinkContext
    ) {
        // Only http(s) and Markdown document links become clickable. The
        // coordinator intercepts `.link` clicks and routes them through the
        // URLClassifier/MarkdownLinkIntercept safety pipeline; unsupported
        // file URLs and custom schemes are left as plain text.
        if let dest = run.linkDestination {
            let linkURL: URL?
            if let url = URL(string: dest),
                let scheme = url.scheme?.lowercased()
            {
                let isRemoteDocumentLinkContext = links.remoteDocumentLinkIdentity != nil
                let isAllowedWeb = scheme == "https" || scheme == "http"
                let isAllowedLocalDocument =
                    !isRemoteDocumentLinkContext
                    && MarkdownLinkIntercept.shouldOpenAsDocument(url)
                linkURL = (isAllowedWeb || isAllowedLocalDocument) ? url : nil
            } else if let remoteIdentity = links.remoteDocumentLinkIdentity {
                linkURL = RemoteMarkdownReference.linkURL(
                    forMarkdownDestination: dest,
                    relativeTo: remoteIdentity
                )
            } else {
                linkURL = MarkdownLinkIntercept.documentURL(
                    forMarkdownDestination: dest,
                    relativeTo: links.relativeLinkBaseURL
                )
            }
            if let linkURL,
                links.allowsDocumentLinks || !isDocumentLink(linkURL)
            {
                applyLinkAttributes(to: result, url: linkURL, range: range)
            }
        } else if links.allowsDocumentLinks, shouldAutoLinkBareRelativePaths(in: run) {
            applyBareRelativeDocumentLinks(
                to: result,
                runText: run.text,
                runRange: range,
                relativeTo: links.relativeLinkBaseURL,
                remoteDocumentLinkIdentity: links.remoteDocumentLinkIdentity
            )
        }
    }

    private static func isDocumentLink(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == RemoteMarkdownReference.remoteMarkdownLinkScheme {
            return true
        }
        if case .document = MarkdownLinkRouting.route(url) {
            return true
        }
        return false
    }

    private static func shouldAutoLinkBareRelativePaths(in run: RenderedRun) -> Bool {
        guard !run.monospaced else { return false }
        switch run.style {
        case .frontMatter, .code, .diffLine:
            return false
        default:
            return true
        }
    }

    private static func applyBareRelativeDocumentLinks(
        to result: NSMutableAttributedString,
        runText: String,
        runRange: NSRange,
        relativeTo relativeLinkBaseURL: URL?,
        remoteDocumentLinkIdentity: ResourceIdentity?
    ) {
        guard relativeLinkBaseURL != nil || remoteDocumentLinkIdentity != nil else { return }

        let nsText = runText as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        bareRelativeMarkdownPathRegex?.enumerateMatches(in: runText, range: fullRange) { match, _, _ in
            guard let match else { return }
            let candidate = nsText.substring(with: match.range)
            let linkURL: URL?
            if let remoteIdentity = remoteDocumentLinkIdentity {
                linkURL = RemoteMarkdownReference.linkURL(
                    forMarkdownDestination: candidate,
                    relativeTo: remoteIdentity
                )
            } else {
                linkURL = MarkdownLinkIntercept.documentURL(
                    forMarkdownDestination: candidate,
                    relativeTo: relativeLinkBaseURL
                )
            }
            guard let linkURL else {
                return
            }

            applyLinkAttributes(
                to: result,
                url: linkURL,
                range: NSRange(
                    location: runRange.location + match.range.location,
                    length: match.range.length
                )
            )
        }
    }

    private static func applyLinkAttributes(
        to result: NSMutableAttributedString,
        url: URL,
        range: NSRange
    ) {
        result.addAttribute(.link, value: url, range: range)
        // Keep link styling independent of the text view's linkTextAttributes.
        result.addAttribute(.foregroundColor, value: NSColor.controlAccentColor, range: range)
        result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
    }

    // MARK: - Highlight application

    /// Sets highlight backgrounds over every `.markID` range without changing
    /// the string's characters.
    static func applyHighlights(
        _ attr: NSMutableAttributedString,
        highlightColor: NSColor,
        resolvedIDs: Set<String> = [],
        hiddenIDs: Set<String> = []
    ) {
        attr.beginEditing()
        defer { attr.endEditing() }
        attr.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: attr.length))

        // Resolved annotations swap to a neutral gray — a categorical hue
        // difference, not a fainter version of the open color, so the state
        // survives low-contrast displays and Increase Contrast (WCAG 1.4.1).
        let resolvedColor = NSColor.systemGray.withAlphaComponent(
            max(highlightColor.alphaComponent * 0.8, 0.18)
        )
        attr.enumerateAttribute(
            .markID,
            in: NSRange(location: 0, length: attr.length),
            options: []
        ) { value, range, _ in
            guard let markID = value as? String, !hiddenIDs.contains(markID) else { return }
            let color = resolvedIDs.contains(markID) ? resolvedColor : highlightColor
            attr.addAttribute(.backgroundColor, value: color, range: range)
        }
    }

    // MARK: - Luminance helper

    /// WCAG 2.1 relative luminance. Keep in sync with `HighlightContrast` and
    /// `AwColor`; they share the 0.18 dark-threshold.
    private static func relativeLuminance(_ color: NSColor) -> Double {
        func linearize(_ value: CGFloat) -> Double {
            let component = Double(value)
            return component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(color.redComponent)
            + 0.7152 * linearize(color.greenComponent)
            + 0.0722 * linearize(color.blueComponent)
    }
}
