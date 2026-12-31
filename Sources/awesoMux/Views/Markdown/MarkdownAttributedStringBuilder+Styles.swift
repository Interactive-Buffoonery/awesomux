import AppKit
import AwesoMuxCore
import DesignSystem
// Only the type: a full `import SwiftUI` shadows Core's `TableColumnAlignment`.
import struct SwiftUI.Color

extension MarkdownAttributedStringBuilder {
    // MARK: - Font resolution

    static func font(for run: RenderedRun) -> NSFont {
        if run.monospaced {
            // This early return bypasses `.tableHeader` below.
            if case .tableHeader = run.style {
                return monoFont(bold: true, italic: run.italic)
            }
            return monoFont(bold: run.bold, italic: run.italic)
        }
        switch run.style {
        case .frontMatter:
            return monoFont(bold: false, italic: false)
        case .heading(let level):
            return headingFont(level: level, italic: run.italic)
        case .code:
            return monoFont(bold: run.bold, italic: run.italic)
        case .diffLine:
            // Never bold or italic (the builder emits diff lines with no inline
            // style), so one cached font serves every line of the document.
            return diffLineFont
        case .tableHeader:
            return bodyFont(bold: true, italic: run.italic)
        case .tableCell:
            return bodyFont(bold: run.bold, italic: run.italic)
        default:
            return bodyFont(bold: run.bold, italic: run.italic)
        }
    }

    private static func bodyFont(bold: Bool, italic: Bool) -> NSFont {
        let base = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        return applyTraits(to: base, bold: bold, italic: italic)
    }

    private static func headingFont(level: Int, italic: Bool) -> NSFont {
        let size: CGFloat
        switch level {
        case 1: size = 28
        case 2: size = 22
        case 3: size = 18
        case 4: size = 16
        case 5: size = 14
        default: size = 13
        }
        let base = NSFont.systemFont(ofSize: size, weight: .bold)
        return applyTraits(to: base, bold: false, italic: italic)
    }

    // MARK: - Diff lines

    /// The three palette hues a diff needs, resolved once per document rather
    /// than once per line.
    ///
    /// Resolved against the terminal background when the caller knows it: the
    /// document sits on the terminal surface, whose color is independent of
    /// app appearance, so a dynamic token keyed off light/dark mode
    /// can land Mocha green on a Latte-bright terminal at 1.5:1 and take the
    /// gutter sign — the one non-color cue — with it. Without a background the
    /// dynamic token is the best available guess.
    struct DiffPalette {
        let added: NSColor
        let removed: NSColor
        let hunk: NSColor

        init(terminalBackground: NSColor?) {
            if let terminalBackground {
                let background = Color(nsColor: terminalBackground)
                added = NSColor(Color.awesoMux.terminalHue(.green, terminalBackground: background))
                removed = NSColor(Color.awesoMux.terminalHue(.red, terminalBackground: background))
                hunk = NSColor(Color.awesoMux.terminalHue(.blue, terminalBackground: background))
            } else {
                added = NSColor(Color.awesoMux.green)
                removed = NSColor(Color.awesoMux.red)
                hunk = NSColor(Color.awesoMux.blue)
            }
        }

        /// The row wash for a diff line, at full alpha: the overlay applies its own.
        func tint(_ kind: DiffLineKind) -> NSColor? {
            switch kind {
            case .added: return added
            case .removed: return removed
            case .hunk: return hunk
            case .meta, .context: return nil
            }
        }
    }

    /// Added and removed lines keep body-colored text over a full-row wash of
    /// the palette's green or red (see `DiffPalette.tint`), the way a review
    /// surface reads rather than a terminal: a hundred-line addition in solid
    /// green is a wall, the same lines on a faint tint are still code. Hunk
    /// headers take blue as a landmark; file headers dim toward the body color
    /// rather than taking a hue of their own, because they are navigation, not
    /// change — dimmed to the front-matter level, which is the floor this file
    /// already accepts for secondary text.
    static func diffLineColor(_ kind: DiffLineKind, textColor foreground: NSColor, palette: DiffPalette) -> NSColor {
        switch kind {
        case .added, .removed, .context: return foreground.withAlphaComponent(0.85)
        case .hunk: return palette.hunk
        case .meta: return foreground.withAlphaComponent(0.62)
        }
    }

    /// A wrapped diff line continues under its content, past the one-column
    /// `+`/`-` gutter, so the gutter stays a straight edge down the block. Two
    /// monospace advances, not one: a single column reads as a stray indent.
    ///
    /// Built once: a document at the renderer's budget has tens of thousands
    /// of diff lines, and every one carries this same style. Neither
    /// `NSParagraphStyle` nor `NSFont` is `Sendable` in the SDK, but both are
    /// immutable once built, which is what `nonisolated(unsafe)` asserts here.
    nonisolated(unsafe) static let diffLineParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        let advance = (" " as NSString).size(withAttributes: [.font: diffLineFont]).width
        style.headIndent = advance * 2
        return style.copy() as? NSParagraphStyle ?? .default
    }()

    nonisolated(unsafe) private static let diffLineFont: NSFont = monoFont(bold: false, italic: false)

    /// A branch-changes section heading is indented to clear the fold
    /// chevron `CommentBadgeOverlay` draws at the leading edge; a wrapped
    /// heading line indents the same amount so it doesn't run under the
    /// chevron on the first line only.
    nonisolated(unsafe) static let sectionHeadingParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = sectionHeadingGutter
        style.headIndent = sectionHeadingGutter
        return style.copy() as? NSParagraphStyle ?? .default
    }()

    /// The H2 font, exposed for the sticky header, which renders the current
    /// section's heading text outside this builder's run loop.
    static func sectionHeadingFont() -> NSFont { headingFont(level: 2, italic: false) }

    private static func monoFont(bold: Bool, italic: Bool) -> NSFont {
        let base = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: bold ? .bold : .regular)
        return applyTraits(to: base, bold: false, italic: italic)
    }

    private static func applyTraits(to font: NSFont, bold: Bool, italic: Bool) -> NSFont {
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        guard !traits.isEmpty else { return font }
        let symbolicTraits = NSFontDescriptor.SymbolicTraits(rawValue: UInt32(traits.rawValue))
        let descriptor = font.fontDescriptor.withSymbolicTraits(symbolicTraits)
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }
}
