import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - CommentBadgeOverlay

/// A transparent overlay view that draws `•••` pills at the TRAILING edge of the
/// LAST glyph in each `<mark>` span, plus an "add" pill for the current selection.
/// Pills are rendered via `NSView.draw(_:)` — the 1:1 text-storage invariant is
/// maintained (no characters inserted).
///
/// ## Placement
/// The overlay is added as a subview *of the `NSTextView` itself*, sized to the
/// text view's bounds. Because it is a child of the (flipped) documentView, it
/// scrolls with the document automatically — the clip view moves the documentView,
/// and the overlay rides along. All pill rects live in the **text view's flipped
/// coordinate space** (origin top-left, +Y down), and this view overrides
/// `isFlipped` to match so that space is shared 1:1 with no extra conversion.
///
/// ## Hit testing
/// `hitTest` returns `self` only for pill rects; nil elsewhere so clicks pass
/// through to the text view beneath.
@MainActor
final class CommentBadgeOverlay: NSView {

    /// Match the host `NSTextView`, which is flipped. Pill rects are computed in
    /// text-view (flipped) space; sharing the flip means no Y inversion when the
    /// overlay draws them — the bug that placed top-of-document pills at the pane
    /// bottom.
    override var isFlipped: Bool { true }

    // MARK: - Model

    struct Pill {
        let markID: String?  // the annotation id; nil for the "add" pill
        let displayNumber: Int?  // 1-based badge ordinal for accessibility; nil for "add"
        let rect: NSRect  // in overlay's coordinate space
    }

    var pills: [Pill] = []

    /// Keep Find independent of the selection used by annotations and by
    /// transcript reload deferral, including when the match crosses a mark.
    var findMatch: NSRange? {
        didSet {
            if findMatch != oldValue { needsDisplay = true }
        }
    }

    /// Cell border rects to stroke, in overlay (== text-view flipped) space.
    var tableBorderRects: [NSRect] = []

    /// Alpha of the full-width row washes behind added/removed diff lines.
    /// Drawn over the text (this view is a subview of the text view), which is
    /// why it is low enough that glyphs beneath keep their color to the eye.
    static let diffTintAlpha: CGFloat = 0.14

    /// Per-cell info for accessibility: each table cell's grid position, rect (overlay
    /// space), and text. Lets VoiceOver announce a body cell together with its column
    /// header ("Status: Active") instead of reading the table as a run-on line.
    struct TableCellInfo { let grid: TableCellGrid; let rect: NSRect; let text: String }
    var tableCellInfos: [TableCellInfo] = []

    /// One branch-changes file section's drawn chrome and click target.
    struct SectionChrome: Equatable {
        let key: String
        let title: String
        let headingRect: NSRect
        let rowRect: NSRect
        let collapsed: Bool
        let added: Int
        let removed: Int
        /// False for a fence-less section (a pure rename or mode-only change):
        /// there is nothing to hide, so it draws no chevron and takes no click.
        let foldable: Bool
    }

    /// Inputs for the section chrome. Set before `updateBadges`; nil disables it.
    var sectionCounts: [String: (added: Int, removed: Int)]?
    var sectionTitles: [String: String] = [:]
    var foldableKeys: Set<String> = []
    var collapsedSections: Set<String> = []

    /// Tint hues for the counts; set from the builder's `DiffPalette` by
    /// `MarkdownTextView`. `hunkRuleColor` nil ⇒ no hairline drawn.
    var addedCountColor: NSColor = .systemGreen
    var removedCountColor: NSColor = .systemRed
    var hunkRuleColor: NSColor? {
        didSet { if oldValue != hunkRuleColor { needsDisplay = true } }
    }
    /// Full-alpha terminal text color for the fold chevron. The chevron is an
    /// affordance, not a hairline, so it does not share the border's dimming —
    /// and the sticky header draws its own chevron at full alpha, so a dimmed
    /// one here made the same glyph change weight as it pinned.
    var chevronColor: NSColor? {
        didSet { if oldValue != chevronColor { needsDisplay = true } }
    }

    var sectionChrome: [SectionChrome] = []

    /// The section currently repeated in the sticky header. That header is
    /// the sole VoiceOver identity for the pinned file; omitting it here
    /// avoids a duplicate button for the same heading.
    var pinnedSectionKey: String? {
        didSet {
            guard oldValue != pinnedSectionKey else { return }
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    /// Cached inputs so a plain relayout recomputes heading geometry, mirroring
    /// the border cache. Cleared for documents with no sections.
    weak var sectionTextView: NSTextView?
    var sectionAttr: NSAttributedString?

    /// Cached inputs for recomputing table borders on a plain relayout (e.g. a pane
    /// resize) that doesn't route through `updateBadges`. The text view is weak (the
    /// overlay must not keep it alive); the attributed string is a strong reference
    /// to the SAME instance the text storage holds, cleared when the document has no
    /// tables so table-free docs skip the per-layout recompute entirely.
    weak var borderTextView: NSTextView?
    var borderAttr: NSAttributedString?

    /// Cached inputs so a plain relayout (pane resize) recomputes PILL positions
    /// too, mirroring the border cache above. Without this, a resize that
    /// rewraps marked text left pills — and their mouse/accessibility hit
    /// targets — at pre-reflow coordinates until the next source/highlight/
    /// filter change. Cleared for annotation-free
    /// documents so they keep the nil fast-path in `layout()`.
    weak var badgeTextView: NSTextView?
    var badgeAttr: NSAttributedString?
    var badgeDisplayNumbers: [String: Int] = [:]
    var badgeHiddenIDs: Set<String> = []

    /// Stroke color for table cell borders. Set by `MarkdownTextView.updateNSView`
    /// from the adaptive text color. Nil ⇒ no borders drawn.
    var tableBorderColor: NSColor? {
        didSet { if oldValue != tableBorderColor { needsDisplay = true } }
    }

    // MARK: - Callbacks

    /// Called when a numbered pill is clicked. Arguments: annotation id, pill rect in
    /// overlay coordinates, the overlay view itself (for NSPopover anchoring).
    var onPillClicked: ((String, NSRect, NSView) -> Void)?

    /// Called when the "add" pill is clicked.
    var onAddPillClicked: ((NSRect, NSView) -> Void)?

    /// Called when a file section's heading row is clicked or its accessibility
    /// button is pressed. The argument is the section key.
    var onSectionToggled: ((String) -> Void)?

    /// Called when the computed section chrome changes (new geometry, new fold
    /// state, or none at all). The sticky header reads `sectionChrome` from here.
    var onSectionChromeChanged: (() -> Void)?

    /// Whether snapshot-backed annotation actions can run. Existing pills stay
    /// visible while disabled because they still identify commented text.
    var annotationsInteractive = true

    // MARK: - Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = false
    }

    // MARK: - Layout

    /// The overlay autoresizes with the text view, so a pane resize reflows the text
    /// beneath it WITHOUT routing through `updateBadges` (which only fires on a
    /// source/highlight change). Recompute pill AND table border geometry here so
    /// both track the reflowed glyph positions instead of drawing (and hit-testing)
    /// at stale coordinates.
    override func layout() {
        super.layout()
        if let attr = badgeAttr, let textView = badgeTextView {
            // Runs updateTableBorders internally and sets needsDisplay.
            updateBadges(
                attr: attr,
                textView: textView,
                displayNumbers: badgeDisplayNumbers,
                hiddenIDs: badgeHiddenIDs
            )
        } else if let attr = borderAttr, let textView = borderTextView {
            updateTableBorders(attr: attr, textView: textView)
            updateSectionChrome(attr: attr, textView: textView)
            needsDisplay = true
        } else if let attr = sectionAttr, let textView = sectionTextView {
            // A branch-changes document has sections but no marks and no tables,
            // so neither cache above holds it.
            updateSectionChrome(attr: attr, textView: textView)
            needsDisplay = true
        }
    }

    // MARK: - Hit testing

    /// Return self for pill and fold-chevron rects so mouseDown fires; nil elsewhere
    /// so clicks pass through to the text view. `point` arrives in the SUPERVIEW's
    /// space, so convert into our bounds space (the overlay shares the text view's
    /// flipped origin, but convert explicitly so this stays correct if the frame
    /// ever offsets).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        // Ahead of the interactive gate: folding is not an annotation action, and
        // a tab reopened from the render cache has annotations off, so a check
        // after the guard would be unreachable exactly then.
        if sectionChrome.contains(where: { sectionToggleRect(for: $0)?.contains(local) == true }) {
            return self
        }
        guard annotationsInteractive else { return nil }
        return pills.contains { $0.rect.contains(local) } ? self : nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for chrome in sectionChrome where chrome.foldable {
            if let rect = sectionToggleRect(for: chrome) {
                addCursorRect(rect, cursor: .pointingHand)
            }
        }
    }

    // MARK: - Mouse handling

    override func mouseDown(with event: NSEvent) {
        dispatchClick(at: convert(event.locationInWindow, from: nil))
    }

    /// Test seam: runs the same dispatch as `mouseDown` for a point in overlay space.
    func simulateClick(at point: NSPoint) {
        dispatchClick(at: point)
    }

    private func dispatchClick(at point: NSPoint) {
        if let chrome = sectionChrome.first(where: {
            sectionToggleRect(for: $0)?.contains(point) == true
        }) {
            onSectionToggled?(chrome.key)
            return
        }
        guard annotationsInteractive else { return }
        guard let pill = pills.first(where: { $0.rect.contains(point) }) else { return }
        if let markID = pill.markID {
            onPillClicked?(markID, pill.rect, self)
        } else {
            onAddPillClicked?(pill.rect, self)
        }
    }

    private func sectionToggleRect(for chrome: SectionChrome) -> NSRect? {
        guard chrome.foldable, let textView = superview as? NSTextView else { return nil }
        return NSRect(
            x: textView.textContainerInset.width,
            y: chrome.headingRect.minY,
            width: MarkdownAttributedStringBuilder.sectionHeadingGutter,
            height: Self.sectionHeadingLineHeight)
    }

    // MARK: - Accessibility

    // The pills are custom-drawn rects with mouse-only hit-testing, so VoiceOver has
    // nothing to land on by default — yet they're the *only* way to view/edit/delete a
    // comment or add one. Expose each pill as a pressable button child whose press runs
    // the same callback a click would, so the comment affordances are operable without
    // a mouse. Elements are rebuilt on demand from the current pill list.
    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func accessibilityChildren() -> [Any]? {
        guard window != nil else { return [] }
        return pillAccessibilityChildren() + sectionAccessibilityChildren() + materializedTableElements()
    }

    /// The built AXTable tree, or nil when it has not been materialized since the
    /// last structural change. Building costs ~20 `TableCellAccessibilityElement`s
    /// per table — each dragging a weak-reference container, an index-range value
    /// pair, a frame closure and a localized label — which measured as the single
    /// largest allocation cost of rendering a table-heavy document, paid by every
    /// user whether or not an assistive client ever asks. `accessibilityChildren()`
    /// is the only door in and already refuses without a window, so deferring the
    /// build there means VoiceOver pays once on first query instead of everyone
    /// paying once per render.
    var builtTableElements: [TableCellAccessibilityElement]?
    var tableAXFrames: [TableAXNode: NSRect] = [:]
    /// Structure fingerprint of the current grids (texts + shape, no geometry),
    /// one hash per table. The element tree rebuilds — and `.layoutChanged`
    /// posts — only when this changes; pure reflows just refresh
    /// `tableAXFrames`. Hash-based rather than delimiter-joined strings so
    /// pathological cell text can't alias token boundaries into a collision.
    var tableStructureSignature: [Int] = []

    /// The built section buttons, or nil when a structural change has retired
    /// them. Same contract as the AXTable tree above: VoiceOver holds these
    /// while the user navigates, so a fold — which changes only value and
    /// geometry — must hand back the SAME identities with fresh state, or the
    /// cursor drops and the announced value is whatever was true at build time.
    /// Elements are addressed by POSITION in `sectionChrome`; the
    /// signature below rebuilds them whenever that ordering can have moved.
    var builtSectionElements: [PillAccessibilityElement]?
    /// Per-section fingerprint of everything baked into an element at build
    /// time — identity, spoken label, and role. Value and frame are resolved
    /// live and are deliberately absent.
    var sectionStructureSignature: [Int] = []

    /// The `.diffSectionKey` heading ranges of `attr`, scanned once per
    /// attributed-string instance. The scan itself walks every attribute run of
    /// the document — tens of thousands on a large diff — so it must not repeat
    /// on the layout ticks a pane drag fires; only the per-heading rect
    /// resolution below is cheap enough for that.
    var sectionRangeAttr: NSAttributedString?
    var sectionRanges: [(key: String, range: NSRange)] = []

    /// Test seam: how many times the whole-document `.diffSectionKey` walk has
    /// actually run. The cache above is the difference between a fold costing
    /// one document walk and costing three (the sync pass, the async
    /// pass, and the layout that follows), which no wall-clock assertion can
    /// state deterministically.
    var sectionKeyEnumerationCountForTesting = 0

    /// Recompute table cell border rects from the `.tableCellGrid` attribute ranges.
    /// Each cell's rect is the union of its per-line glyph rects (converted to
    /// text-view/overlay space), padded to sit just outside the text. A cell that
    /// laid out across more than one line fragment means its row wrapped — the
    /// tab-stop column model no longer matches the glyphs, so that table's grid is
    /// suppressed instead of stroking rules through wrapped text. The container is
    /// infinite (wide tables overflow into a horizontal scroll,
    /// they don't wrap), so this suppression is a safety net, not the norm.
    /// The `.tableCellGrid` cell ranges of `attr`, scanned once per attributed-
    /// string instance — the same deal `sectionKeyRanges` gets, and for the same
    /// reason: the scan walks EVERY attribute run of the document, and a fold
    /// runs `updateBadges` twice (the sync pass and the async layout pass) on
    /// top of every layout tick a pane drag fires. Only the per-cell rect
    /// resolution below is cheap enough to repeat.
    ///
    /// Weak, unlike `sectionRangeAttr`: the text storage owns this string, and a
    /// table-free document has no `borderAttr` clear to piggyback on, so a
    /// strong reference here would pin a large diff's storage for the pane's
    /// lifetime. A deallocated string zeroes the reference and the next pass
    /// simply re-scans.
    weak var tableRangeAttr: NSAttributedString?
    struct TableCellRange {
        let grid: TableCellGrid
        let range: NSRange
        let text: String
    }

    var tableRanges: [TableCellRange] = []

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let textView = superview as? NSTextView {
            drawFindMatch(in: textView)
            let rows = Self.diffRows(intersecting: dirtyRect, in: textView, width: bounds.width)
            for tint in rows.tints {
                tint.color.withAlphaComponent(Self.diffTintAlpha).setFill()
                tint.rect.fill()
            }
            if let ruleColor = hunkRuleColor {
                ruleColor.setFill()
                for rule in rows.rules { rule.fill() }
            }
            if !sectionChrome.isEmpty {
                let inset = textView.textContainerInset
                let clipRect = countsBadgeClipRect
                for chrome in sectionChrome where chrome.rowRect.intersects(dirtyRect) {
                    if chrome.foldable { drawChevron(for: chrome, inset: inset) }
                    drawCounts(for: chrome, clipRect: clipRect, inset: inset)
                }
            }
        }
        // Table borders next, behind pills. NSTextTable is TextKit 1 only, so we
        // draw the grid ourselves. Each entry is a 1pt-thin rule rect — fill it so
        // the width stays exactly 1pt (stroking a thin rect doubles the visual line).
        if let borderColor = tableBorderColor, !tableBorderRects.isEmpty {
            borderColor.setFill()
            for rect in tableBorderRects {
                rect.fill()
            }
        }
        for pill in pills {
            drawPill(at: pill.rect, isAdd: pill.markID == nil)
        }
    }
}
