import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension CommentBadgeOverlay {
    func updateAddPill(trailingRect: NSRect?) {
        pills.removeAll { $0.markID == nil }

        guard let trailingRect else {
            needsDisplay = true
            return
        }

        pills.append(
            Pill(
                markID: nil,
                displayNumber: nil,
                rect: Self.pillRect(afterTrailingRect: trailingRect)
            ))
        needsDisplay = true
    }

    // MARK: - Pure geometry helpers

    /// The trailing-edge rect of the **last character** of `range`, expressed in the
    /// text view's (flipped) coordinate space — the same space this overlay uses.
    ///
    /// `firstRect(forCharacterRange:)` returns a SCREEN rect; this converts
    /// screen → window → text-view. Returns `nil` when layout/window is unavailable
    /// (e.g. before the view is on screen) so the caller can skip that pill rather
    /// than place it at a bogus origin.
    static func glyphTrailingRectInTextView(
        lastCharOf range: NSRange,
        in textView: NSTextView
    ) -> NSRect? {
        guard range.length > 0 else { return nil }
        let lastCharRange = NSRange(location: NSMaxRange(range) - 1, length: 1)
        var actualRange = NSRange()
        let screenRect = textView.firstRect(
            forCharacterRange: lastCharRange,
            actualRange: &actualRange
        )
        return textViewRect(fromScreenRect: screenRect, in: textView)
    }

    static func textViewRect(fromScreenRect screenRect: NSRect, in textView: NSTextView) -> NSRect? {
        guard screenRect != .zero, let window = textView.window else { return nil }
        let windowRect = window.convertFromScreen(screenRect)
        return textView.convert(windowRect, from: nil)
    }

    /// Builds the pill's rect immediately after the trailing edge of `trailingRect`,
    /// vertically centred on it. Pure function of the trailing rect + the pill's
    /// intrinsic size — unit-testable without a live view tree.
    static func pillRect(afterTrailingRect trailingRect: NSRect) -> NSRect {
        let labelSize = ("•••" as NSString).size(withAttributes: [.font: pillFontStatic()])
        let pillHeight = labelSize.height + 4
        let pillWidth = labelSize.width + 8
        let origin = NSPoint(
            x: trailingRect.maxX + 4,
            y: trailingRect.midY - pillHeight / 2
        )
        return NSRect(origin: origin, size: NSSize(width: pillWidth, height: pillHeight))
    }

    // MARK: - Drawing

    func drawFindMatch(in textView: NSTextView) {
        guard let match = findMatch, let manager = textView.textLayoutManager,
            let content = textView.textContentStorage,
            let start = content.location(content.documentRange.location, offsetBy: match.location),
            let end = content.location(start, offsetBy: match.length),
            let range = NSTextRange(location: start, end: end)
        else { return }
        let origin = textView.textContainerOrigin
        NSColor.findHighlightColor.withAlphaComponent(0.4).setFill()
        manager.enumerateTextSegments(in: range, type: .standard, options: [.rangeNotRequired]) { _, rect, _, _ in
            rect.offsetBy(dx: origin.x, dy: origin.y).fill()
            return true
        }
    }

    nonisolated static func countsBadgeText(added: Int, removed: Int) -> String {
        "+\(added) \u{2212}\(removed)"
    }

    /// First-line height of a section heading, so chrome stays on the first line
    /// of a heading that wrapped.
    static let sectionHeadingLineHeight: CGFloat = {
        let font = MarkdownAttributedStringBuilder.sectionHeadingFont()
        return font.ascender - font.descender + font.leading
    }()

    private static let countsBadgeFont = NSFont.monospacedDigitSystemFont(
        ofSize: 11, weight: .semibold)

    func drawChevron(for chrome: SectionChrome, inset: NSSize) {
        let tint = chevronColor ?? .labelColor
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        guard
            let image = NSImage(
                systemSymbolName: chrome.collapsed ? "chevron.right" : "chevron.down",
                accessibilityDescription: nil
            )?.withSymbolConfiguration(configuration)
        else { return }
        let gutter = MarkdownAttributedStringBuilder.sectionHeadingGutter
        let size = image.size
        image.draw(
            in: NSRect(
                x: inset.width + (gutter - size.width) / 2,
                y: chrome.headingRect.minY + (Self.sectionHeadingLineHeight - size.height) / 2,
                width: size.width,
                height: size.height))
    }

    private static let countsBadgePadding: CGFloat = 4

    /// The scrolled visible region in overlay (== document) space. The badge is
    /// pinned to the CLIP's trailing edge, not this view's: the
    /// text view is max(clip width, widest line), so a wide unwrapped line would
    /// otherwise push the badge outside the visible pane — and the clip's
    /// `origin.x` moves with a horizontal scroll, which the width alone misses.
    var countsBadgeClipRect: NSRect {
        (superview as? NSTextView)?.enclosingScrollView?.contentView.bounds ?? bounds
    }

    /// Background rect of one section's counts badge. Pure, so a test can assert
    /// the badge stays inside the visible x range after a horizontal scroll.
    static func countsBadgeRect(
        added: Int, removed: Int, headingMinY: CGFloat, clipRect: NSRect, inset: NSSize
    ) -> NSRect {
        let text = countsBadgeText(added: added, removed: removed) as NSString
        let size = text.size(withAttributes: [.font: countsBadgeFont])
        // Padding on BOTH sides of the text, inside the trailing inset: the
        // origin backs off two paddings so the plate's right edge lands on the
        // inset instead of one padding past it.
        return NSRect(
            x: clipRect.maxX - inset.width - size.width - countsBadgePadding * 2,
            y: headingMinY + (sectionHeadingLineHeight - size.height) / 2 - 1,
            width: size.width + countsBadgePadding * 2,
            height: size.height + 2)
    }

    func drawCounts(for chrome: SectionChrome, clipRect: NSRect, inset: NSSize) {
        let text = Self.countsBadgeText(added: chrome.added, removed: chrome.removed)
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [.font: Self.countsBadgeFont, .foregroundColor: addedCountColor])
        let minus = (text as NSString).range(of: "\u{2212}")
        if minus.location != NSNotFound {
            attributed.addAttribute(
                .foregroundColor, value: removedCountColor,
                range: NSRange(
                    location: minus.location, length: (text as NSString).length - minus.location))
        }
        let background = Self.countsBadgeRect(
            added: chrome.added, removed: chrome.removed, headingMinY: chrome.headingRect.minY,
            clipRect: clipRect, inset: inset)
        // Lower than `diffTintAlpha` on purpose: that alpha is calibrated for a
        // wash lying OVER glyphs, where it has to stay readable. This is a chip
        // in the empty trailing margin, where the same value reads as a box.
        (tableBorderColor ?? .labelColor).withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).fill()
        attributed.draw(
            at: NSPoint(x: background.minX + Self.countsBadgePadding, y: background.minY + 1))
    }

    private func pillFont() -> NSFont { Self.pillFontStatic() }

    static func pillFontStatic() -> NSFont {
        NSFont.systemFont(ofSize: 10, weight: .medium)
    }

    func drawPill(at rect: NSRect, isAdd: Bool) {
        let pillLabel = "•••"
        let font = pillFont()

        // Opaque Catppuccin Mauve pill background so the pill
        // occludes text behind it and reads as a solid affordance. The add-pill uses
        // the same hue at 0.55 alpha so it reads as a lighter "pending" state while
        // still covering text beneath it.
        // Use the public Color.awesoMux design-system API; NSColor(Color) resolves the dynamic
        // SwiftUI color to the current appearance.
        let mauveColor = NSColor(Color.awesoMux.mauve)
        let bgColor =
            isAdd
            ? mauveColor.withAlphaComponent(0.55)
            : mauveColor.withAlphaComponent(0.96)

        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        bgColor.setFill()
        path.fill()

        // Glyph color: on the opaque pill use the Catppuccin base (near-black dark bg /
        // near-white light bg) for maximum contrast; on the translucent add pill use the
        // fully-saturated mauve so the dots still read against variable document bgs.
        let glyphColor: NSColor =
            isAdd
            ? mauveColor
            : NSColor(Color.awesoMux.surface.window)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: glyphColor,
        ]

        let labelSize = (pillLabel as NSString).size(withAttributes: attrs)
        let textOrigin = NSPoint(
            x: rect.minX + (rect.width - labelSize.width) / 2,
            y: rect.minY + (rect.height - labelSize.height) / 2
        )
        (pillLabel as NSString).draw(at: textOrigin, withAttributes: attrs)
    }

}
