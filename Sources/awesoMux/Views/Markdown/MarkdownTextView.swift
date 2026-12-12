import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

// MARK: - SelectionAwareTextView

/// NSTextView subclass that notifies a coordinator when the user finalizes a
/// mouse-based selection. We override `mouseDown(with:)` rather than `mouseUp`:
///
/// NSTextView handles drag-selection entirely inside a mouse-tracking loop that
/// it starts inside `mouseDown`. `super.mouseDown(with:)` BLOCKS — it does not
/// return until the mouse button is released, having consumed the entire drag
/// (and the implicit mouseUp) internally. As a result, our `mouseUp(with:)`
/// override is frequently NEVER called for drag-selections; AppKit's own tracking
/// loop eats the event before it propagates outward.
///
/// By reading `selectedRange()` immediately AFTER `super.mouseDown(with:)` returns
/// we see the fully-committed post-drag selection synchronously — the tracking loop
/// has finished and the range is stable. We compare to the pre-call `before` range
/// so a plain click (no drag, before==after, length==0) is ignored.
@MainActor
final class SelectionAwareTextView: NSTextView {
    /// Called after mouseDown's tracking loop finalizes the selection. Args: the text view.
    var onSelectionFinished: ((NSTextView) -> Void)? = nil
    var onWindowAttachment: (() -> Void)?
    weak var documentSearch: DocumentSearch?
    /// Copy Mode publishes only what is visibly selected, without rich-text
    /// attributes that can carry hidden review markup or local file URLs.
    var copiesPlainTextOnly = false

    override var acceptsFirstResponder: Bool { isSelectable }
    override var canBecomeKeyView: Bool {
        isSelectable && window != nil && !isHiddenOrHasHiddenAncestor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onWindowAttachment?() }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { (enclosingScrollView as? DocumentTextScrollView)?.showsDocumentFocus = true }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { (enclosingScrollView as? DocumentTextScrollView)?.showsDocumentFocus = false }
        return accepted
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 0x35, let documentSearch, documentSearch.state.isPresented {
            documentSearch.close()
            return
        }
        if DocumentKeyViewTraversal.handle(event, in: window) { return }
        super.keyDown(with: event)
    }

    override func insertTab(_ sender: Any?) { window?.selectNextKeyView(sender) }
    override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(sender) }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        copiesPlainTextOnly ? [.string] : super.writablePasteboardTypes
    }

    override func writeSelection(
        to pasteboard: NSPasteboard,
        type: NSPasteboard.PasteboardType
    ) -> Bool {
        guard copiesPlainTextOnly else {
            return super.writeSelection(to: pasteboard, type: type)
        }
        guard type == .string, let selectedPlainText else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(selectedPlainText, forType: .string)
    }

    override func writeSelection(
        to pasteboard: NSPasteboard,
        types: [NSPasteboard.PasteboardType]
    ) -> Bool {
        guard copiesPlainTextOnly else {
            return super.writeSelection(to: pasteboard, types: types)
        }
        return writeSelection(to: pasteboard, type: .string)
    }

    override func mouseDown(with event: NSEvent) {
        let before = selectedRange()
        super.mouseDown(with: event)  // blocks through NSTextView's drag-tracking loop until mouse-up
        let after = selectedRange()
        guard after.length > 0, after != before else { return }
        onSelectionFinished?(self)
    }

    private var selectedPlainText: String? {
        let source = string as NSString
        let ranges = selectedRanges.compactMap { value -> NSRange? in
            let range = value.rangeValue
            guard range.location != NSNotFound,
                range.length > 0,
                NSMaxRange(range) <= source.length
            else { return nil }
            return range
        }
        guard !ranges.isEmpty else { return nil }
        return ranges.map { source.substring(with: $0) }.joined(separator: "\n")
    }
}

enum TextStorageSelectionPreservation {
    static func canPreserve(
        selection: NSRange,
        current: NSAttributedString,
        replacement: NSAttributedString
    ) -> Bool {
        guard selection.location != NSNotFound,
            selection.length > 0,
            NSMaxRange(selection) <= current.length,
            NSMaxRange(selection) <= replacement.length
        else { return false }

        let currentString = current.string as NSString
        let replacementString = replacement.string as NSString
        let chunkCapacity = min(selection.length, 4_096)
        var currentBuffer = [unichar](repeating: 0, count: chunkCapacity)
        var replacementBuffer = [unichar](repeating: 0, count: chunkCapacity)
        var comparedLength = 0

        while comparedLength < selection.length {
            let chunkLength = min(chunkCapacity, selection.length - comparedLength)
            let range = NSRange(
                location: selection.location + comparedLength,
                length: chunkLength
            )
            currentBuffer.withUnsafeMutableBufferPointer {
                currentString.getCharacters($0.baseAddress!, range: range)
            }
            replacementBuffer.withUnsafeMutableBufferPointer {
                replacementString.getCharacters($0.baseAddress!, range: range)
            }
            guard
                currentBuffer.prefix(chunkLength)
                    .elementsEqual(replacementBuffer.prefix(chunkLength))
            else { return false }
            comparedLength += chunkLength
        }

        return true
    }
}

@MainActor
final class DocumentTextScrollView: NSScrollView {
    var showsDocumentFocus = false {
        didSet {
            wantsLayer = true
            layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
            layer?.borderWidth = showsDocumentFocus ? 2 : 0
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
    }
}

// MARK: - MarkdownTextView

/// NSViewRepresentable wrapper over a selectable, non-editable `NSTextView`
/// backed by `MarkdownAttributedStringBuilder`. Selection→source mapping lives
/// in `SelectionSourceMapping`; this view exposes the seam via
/// `selectedSourceSpan`.
///
/// ## INVARIANT
/// The `NSTextView`'s text storage string equals
/// `doc.runs.map(\.text).joined()` — no badge or markup characters inserted.
/// Highlights are `.backgroundColor` attributes only; badges are drawn by
/// `CommentBadgeOverlay`, a sibling overlay view.
///
/// ## Inputs and callbacks
/// - `selectedSourceSpan`: coordinator sets this from
///   `textViewDidChangeSelection`. Nil when the current selection has no safe
///   source span.
/// - `highlightColor`: highlight tint for `<mark>` runs.
/// - `onPillClicked` (Bigfoot): callback when a comment `•••` pill is clicked.
/// - `onAddPillClicked` (Bigfoot): callback when the add `•••` pill is clicked.
/// - `annotationsInteractive`: disables annotation actions while their source snapshot reloads.
/// - `selectionTouchesMark` (Bigfoot): suppresses the add pill when true.
/// - `onTextViewAvailable` (Bigfoot): surfaces NSTextView reference for popover anchoring.
/// - `scrollAnchorOffset`: source offset to scroll-to on appear.
@MainActor
struct MarkdownTextView: NSViewRepresentable {
    let doc: RenderedDocument

    /// Selected source span in UTF-8 byte offsets.
    @Binding var selectedSourceSpan: Range<Int>?

    // Rendering and scrolling inputs.
    var highlightColor: NSColor = .systemYellow.withAlphaComponent(0.3)
    /// Adaptive text color derived from the terminal background (INT-562 dark-on-dark fix).
    var textColor: NSColor? = nil
    /// The terminal background itself, for hues that must be tuned against the
    /// surface rather than the app appearance (diff line colors).
    var terminalBackground: NSColor? = nil
    /// Directory used to resolve schemeless relative Markdown links in document panes.
    var relativeLinkBaseURL: URL? = nil
    /// When set, schemeless Markdown destinations resolve against this remote
    /// snapshot identity instead of the local cache directory.
    var remoteDocumentLinkIdentity: ResourceIdentity? = nil
    /// Remote snapshots keep document links actionable for Md→Md navigation;
    /// generated read-only documents still render them as plain text.
    var allowsDocumentLinks = true
    /// Whether snapshot-backed annotation actions can run. Pills remain visible
    /// while false so existing comments still provide location context.
    var annotationsInteractive = true
    /// When true, copy writes only `.string` so invisible annotation/link
    /// attributes cannot escape through rich pasteboard representations.
    var copiesPlainTextOnly = false

    // Bigfoot seams
    /// Called when a comment pill is clicked. Args: markID, pill rect in overlay coords, overlay view.
    var onPillClicked: ((String, NSRect, NSView) -> Void)? = nil
    /// Called when the add pill is clicked. Args: pill rect in overlay coords, overlay view.
    var onAddPillClicked: ((NSRect, NSView) -> Void)? = nil
    /// When true, suppress the add pill (selection overlaps an existing mark).
    var selectionTouchesMark: Bool = false
    /// Called once with the NSTextView reference so the parent can anchor NSPopovers.
    var onTextViewAvailable: ((NSTextView) -> Void)? = nil
    /// VoiceOver label for the document text. Empty documents override the
    /// generic default so tab-selection handoff still has a named target.
    var textAccessibilityLabel: String = String(
        localized: "Document content",
        comment: "Accessibility label for a document text view with content")

    /// Fix 3 (INT-562): called when the user FINALISES a text selection (mouseUp with a
    /// non-empty range that does not touch an existing mark). Args: source span, trailing
    /// glyph rect in text-view coords, the text view itself (for NSPopover anchoring).
    /// The parent uses this to auto-present the compose popover without a pill-click step.
    var onSelectionFinalized: ((Range<Int>, NSRect, NSTextView) -> Void)? = nil

    /// Reports whether the text view has any selected characters. Unlike
    /// `selectedSourceSpan`, this also covers selections that cross Markdown
    /// blocks and cannot map to one annotation span, but are still valid copy
    /// selections that a live transcript reload must not discard.
    var onSelectionChanged: ((Bool) -> Void)? = nil

    /// Transcript source updates preserve an unchanged selected substring. If
    /// the selected characters changed, the replacement is deferred instead
    /// of destroying the user's selection.
    var protectsSelectionDuringSourceUpdates = false
    var onSourceUpdateDeferred: (() -> Void)? = nil

    var scrollAnchorOffset: Int? = nil

    /// Called from `makeNSView`/`updateNSView` with closures that read and set
    /// the coordinator's source-anchored scroll position.
    var onRegisterScrollAnchorCapture: ((@escaping @MainActor () -> Int?, @escaping @MainActor (Int) -> Bool) -> Void)? = nil

    /// INT-748 PR2: routes a clicked local-markdown link so the opened tab
    /// inherits this document's terminal association. External links are
    /// unaffected; when nil, document links fall back to `GhosttyRuntime.openURL`.
    var onOpenDocumentLink: ((URL) -> Void)? = nil

    /// Annotation ids whose highlight and pill are suppressed (the pane's
    /// hide-resolved filter, INT-580).
    var hiddenAnnotationIDs: Set<String> = []

    /// Branch-changes file sections. Nil on every other document kind, which
    /// disables folding and the heading chrome wholesale.
    var sectionIndex: BranchDiffSectionIndex? = nil
    /// Section keys whose body is hidden. Owned by `DocumentTabMemory`.
    var collapsedSections: Set<String> = []
    /// A heading row was clicked (or its VoiceOver button pressed).
    var onSectionToggled: ((String) -> Void)? = nil
    var documentSearch: DocumentSearch? = nil

    // MARK: - Folding

    /// The document with every collapsed section's body removed. The index was
    /// built on the unfolded document, and its run ranges address that
    /// document, which is the one this always folds from.
    ///
    /// `nonisolated`: MarkdownTextView is @MainActor and the test suite is not.
    nonisolated static func foldedDocument(
        _ doc: RenderedDocument, index: BranchDiffSectionIndex?, collapsed: Set<String>
    ) -> RenderedDocument {
        guard let index, !collapsed.isEmpty else { return doc }
        let ranges = index.sections.filter { collapsed.contains($0.key) && $0.isFoldable }.map(\.bodyRuns)
        return doc.folding(removingRunRanges: ranges)
    }

    struct FoldTextEdit: Equatable {
        let currentRange: NSRange
        let replacementRange: NSRange
    }

    /// The character edit for one heading toggle. Ranges are UTF-16, matching
    /// `NSAttributedString`. Multi-section changes return nil so Collapse All
    /// and Expand All keep the faster whole-document replacement path.
    nonisolated static func foldTextEdit(
        in doc: RenderedDocument,
        index: BranchDiffSectionIndex,
        from oldCollapsed: Set<String>,
        to newCollapsed: Set<String>
    ) -> FoldTextEdit? {
        var runOffsets = [Int](repeating: 0, count: doc.runs.count + 1)
        for runIndex in doc.runs.indices {
            runOffsets[runIndex + 1] =
                runOffsets[runIndex] + (doc.runs[runIndex].text as NSString).length
        }

        var oldRemovedBefore = 0
        var newRemovedBefore = 0
        var edit: FoldTextEdit?
        for section in index.sections where section.isFoldable {
            guard section.bodyRuns.lowerBound >= 0,
                section.bodyRuns.upperBound <= doc.runs.count
            else { return nil }
            let bodyStart = runOffsets[section.bodyRuns.lowerBound]
            let bodyLength =
                runOffsets[section.bodyRuns.upperBound] - bodyStart
            let wasCollapsed = oldCollapsed.contains(section.key)
            let isCollapsed = newCollapsed.contains(section.key)
            if wasCollapsed != isCollapsed {
                guard edit == nil else { return nil }
                edit = FoldTextEdit(
                    currentRange: NSRange(
                        location: bodyStart - oldRemovedBefore,
                        length: wasCollapsed ? 0 : bodyLength
                    ),
                    replacementRange: NSRange(
                        location: bodyStart - newRemovedBefore,
                        length: isCollapsed ? 0 : bodyLength
                    )
                )
            }
            if wasCollapsed { oldRemovedBefore += bodyLength }
            if isCollapsed { newRemovedBefore += bodyLength }
        }
        return edit
    }

    /// Where a selection — or a bare caret — lands after a fold.
    ///
    /// Pure UTF-16 arithmetic over `doc`'s runs. A fold removes whole runs and
    /// moves nothing else, so a boundary in surviving text shifts by the total
    /// length removed before it; an unfold shifts it forward by what was
    /// re-inserted. A selection that overlaps text this pass hides collapses to
    /// a caret at the fold point — AppKit keeps the stale indices otherwise,
    /// which after a fold highlight unrelated text further down.
    ///
    /// `oldCollapsed` and `newCollapsed` are both applied to the SAME unfolded
    /// `doc`, so one call covers a fold, an unfold, and a Collapse All that does
    /// both at once. Only valid while `doc` and `index` are unchanged across the
    /// pass; the caller checks that before asking.
    ///
    /// Replaces a source-span round trip that lost EVERY multi-line selection
    /// inside a diff fence — diff lines are non-contiguous in source, so the
    /// span snapped out to the whole fence and the text comparison then failed —
    /// and reset every caret to offset 0 (review).
    nonisolated static func preservedSelectionRange(
        _ selection: NSRange,
        in doc: RenderedDocument,
        index: BranchDiffSectionIndex?,
        from oldCollapsed: Set<String>,
        to newCollapsed: Set<String>,
        replacementLength: Int
    ) -> NSRange {
        func hiddenRuns(_ collapsed: Set<String>) -> Set<Int> {
            guard let index, !collapsed.isEmpty else { return [] }
            var out: Set<Int> = []
            for section in index.sections
            where collapsed.contains(section.key) && section.isFoldable {
                out.formUnion(section.bodyRuns)
            }
            return out
        }
        let wasHidden = hiddenRuns(oldCollapsed)
        let isHidden = hiddenRuns(newCollapsed)
        let selectionEnd = selection.location + selection.length

        var oldOffset = 0  // walks the string the selection was taken from
        var newOffset = 0  // walks the string that replaces it
        var lower: Int? = nil
        var upper: Int? = nil
        /// Where the selection first met text this pass removes. Non-nil means
        /// the selection cannot survive as a range.
        var collapsePoint: Int? = nil
        /// Old-string start of the first run this pass removes, so a selection
        /// that resolved nothing can be placed on the correct side of the fold.
        var firstRemovedStart: Int? = nil

        for (runIndex, run) in doc.runs.enumerated() {
            let length = (run.text as NSString).length
            let inOld = !wasHidden.contains(runIndex)
            let inNew = !isHidden.contains(runIndex)
            guard inOld else {
                // Absent from the old string; an unfold puts it back, which
                // pushes everything after it forward in the new one.
                if inNew { newOffset += length }
                continue
            }
            let start = oldOffset
            let end = oldOffset + length
            oldOffset = end
            guard inNew else {
                if firstRemovedStart == nil { firstRemovedStart = start }
                // Half-open on both sides: a boundary sitting exactly on the
                // edge of a removed run belongs to its surviving neighbour.
                if collapsePoint == nil, selection.location < end, selectionEnd > start {
                    collapsePoint = newOffset
                }
                continue
            }
            if lower == nil, selection.location >= start, selection.location <= end {
                lower = newOffset + (selection.location - start)
            }
            if upper == nil, selectionEnd >= start, selectionEnd <= end {
                upper = newOffset + (selectionEnd - start)
            }
            newOffset += length
        }

        if let collapsePoint {
            return NSRange(location: min(max(0, collapsePoint), replacementLength), length: 0)
        }
        guard let lower, let upper, lower <= upper, upper <= replacementLength else {
            // Nothing resolved, so the selection lay past the last surviving
            // run — normally because the document's LAST run is the one folded.
            // Which end it collapses to depends on which side of the fold it
            // started: everything removed sat after it, or before it.
            if let firstRemovedStart, selection.location < firstRemovedStart {
                return NSRange(location: 0, length: 0)
            }
            return NSRange(location: min(max(0, newOffset), replacementLength), length: 0)
        }
        return NSRange(location: lower, length: upper - lower)
    }

    // MARK: - NSViewRepresentable

    func makeCoordinator() -> MarkdownTextViewCoordinator {
        MarkdownTextViewCoordinator(selectedSourceSpan: $selectedSourceSpan)
    }

    func attributedString(for doc: RenderedDocument) -> NSAttributedString {
        MarkdownAttributedStringBuilder.attributedString(
            for: doc,
            textColor: textColor,
            terminalBackground: terminalBackground,
            relativeLinkBaseURL: relativeLinkBaseURL,
            remoteDocumentLinkIdentity: remoteDocumentLinkIdentity,
            allowsDocumentLinks: allowsDocumentLinks,
            sectionIndex: sectionIndex
        )
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = DocumentTextScrollView()
        scrollView.hasVerticalScroller = true
        // INT-687: wide tables overflow horizontally instead of wrapping at the
        // pane edge. autohidesScrollers keeps the horizontal bar invisible for
        // documents whose content fits the pane (prose always does — it wraps).
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        // Give the text view a non-zero initial frame so the width-tracking text
        // container doesn't compute a negative width (frame.width − 2×inset) on
        // the first layout pass, which can produce a single unwrapped line until
        // the first resize. Match the scroll view's content size.
        //
        // Fix 3/mouseDown (INT-562): use SelectionAwareTextView (NSTextView subclass)
        // so we can override mouseDown(with:) to detect finalized selections.
        // NSTextView runs its entire drag-tracking loop inside mouseDown — super.mouseDown
        // blocks until the mouse is released. mouseUp(with:) is therefore often NEVER
        // called for drag-selections because the tracking loop consumes the event.
        // Reading selectedRange() after super.mouseDown returns gives the committed
        // post-drag selection synchronously, with no stale-range race.
        let textView = SelectionAwareTextView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 20, height: 20)
        // INT-687: the container is effectively infinite in BOTH axes. Prose
        // still wraps to the pane, but via per-paragraph tailIndent (see
        // MarkdownTextViewCoordinator.updateDocumentGeometry) instead of the
        // container width — that decoupling is what lets a wide table row run
        // past the pane edge into a horizontal scroll while body text keeps
        // wrapping. The text view does NOT self-size (no resizable flags, no
        // autoresizing): its frame is computed deterministically from layout
        // usage in updateDocumentGeometry, so there is no sizing feedback loop.
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = []
        textView.delegate = context.coordinator
        context.coordinator.onSelectionChanged = onSelectionChanged
        context.coordinator.onSourceUpdateDeferred = onSourceUpdateDeferred
        context.coordinator.installAnnotationVisibilityValidator(in: textView)

        // Wire the mouseDown-tracking-loop callback into the coordinator.
        textView.onSelectionFinished = { [weak coordinator = context.coordinator] tv in
            coordinator?.handleSelectionFinished(in: tv)
        }

        // Accessibility: a non-editable, selectable document. `.staticText`
        // hid the view from the key-view loop's spoken role once it became a
        // keyboard target; a text area is what VoiceOver expects for
        // selectable multi-line content.
        textView.setAccessibilityRole(.textArea)
        textView.setAccessibilityLabel(textAccessibilityLabel)
        scrollView.setAccessibilityElement(false)

        scrollView.documentView = textView

        // Comment and add pills open their associated popovers; selection finalization
        // can also open the composer. Pill hit-testing lives in CommentBadgeOverlay.
        //
        // The overlay is a subview OF THE TEXT VIEW (not the clip view): it then
        // rides the documentView as it scrolls, and shares the text view's flipped
        // coordinate space 1:1 so pill rects need no extra conversion. Adding it as
        // a clip-view sibling (the previous layout) left it non-scrolling AND in a
        // non-flipped space, which inverted Y and dropped top-of-document pills at
        // the pane bottom (INT-562 Bigfoot).
        let overlay = CommentBadgeOverlay(frame: textView.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.annotationsInteractive = annotationsInteractive
        context.coordinator.badgeOverlay = overlay
        textView.addSubview(overlay)
        documentSearch?.attach(to: textView, overlay: overlay)

        context.coordinator.textView = textView
        context.coordinator.annotationsInteractive = annotationsInteractive
        textView.copiesPlainTextOnly = copiesPlainTextOnly

        // INT-687: pane resizes reach the coordinator through the clip view's
        // frame, which is the one geometry the prose wrap width depends on.
        // Selector-based observation self-unregisters on coordinator dealloc.
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MarkdownTextViewCoordinator.clipViewFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: scrollView.contentView
        )

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MarkdownTextViewCoordinator.clipViewBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MarkdownTextViewCoordinator.didEndLiveScroll(_:)),
            name: NSScrollView.didEndLiveScrollNotification,
            object: scrollView
        )

        overlay.onSectionChromeChanged = { [weak coordinator = context.coordinator] in
            coordinator?.sectionChromeDidChange()
        }

        // Surface the NSTextView reference to the parent for popover anchoring.
        onTextViewAvailable?(textView)

        // Register the scroll-anchor capture closure with the parent view.
        onRegisterScrollAnchorCapture?(
            { [weak coordinator = context.coordinator] in
                coordinator?.scrollAnchorSourceOffset()
            },
            { [weak coordinator = context.coordinator] offset in
                coordinator?.scrollToSourceOffset(offset) ?? false
            }
        )

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.setAccessibilityLabel(textAccessibilityLabel)
        (textView as? SelectionAwareTextView)?.copiesPlainTextOnly = copiesPlainTextOnly

        // Table grid stroke color tracks the adaptive body text color (dimmed) so
        // the grid reads on dark and light terminals. Drawn by the badge overlay
        // (a subview whose draw(_:) reliably fires under TextKit 2), not the text
        // view — a plain NSTextView.draw(_:) override is not invoked for the
        // TextKit-2 content pass.
        //
        // The border is the sole cue separating cells, so it carries real
        // information — WCAG 1.4.11 wants >= 3:1 non-text contrast. `textColor` is
        // already the legible body color for this background (high contrast at full
        // alpha); dimming it to 0.35 risked dropping the hairline below the floor.
        // Use 0.5 as the default, and go fully solid when the user has asked the
        // system to Increase Contrast.
        let base = textColor ?? .labelColor
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        context.coordinator.badgeOverlay?.tableBorderColor =
            increaseContrast ? base : base.withAlphaComponent(0.5)
        // The diff hairlines (hunk rules, the sticky bar's bottom edge) resolve
        // against the TERMINAL the document is drawn on, exactly like the table
        // grid above. `Color.aw.border2` is an app-appearance token: on a light
        // terminal under a dark app it resolved to a light hairline on a light
        // surface and vanished (review). Solid under Increase Contrast.
        let hairlineColor = increaseContrast ? base : base.withAlphaComponent(0.14)

        // Only re-build the attributed string when baked-in attributes change.
        // Text color and relative link base are part of the attributed string (not
        // post-passes like highlights), so changes must trigger a full rebuild just
        // like a source change.
        let textColorChanged =
            context.coordinator.lastTextColor != textColor
            || context.coordinator.lastTerminalBackground != terminalBackground
        let linkBaseChanged =
            context.coordinator.lastRelativeLinkBaseURL != relativeLinkBaseURL
            || context.coordinator.lastRemoteDocumentLinkIdentity != remoteDocumentLinkIdentity
        let documentLinkPolicyChanged =
            context.coordinator.lastAllowsDocumentLinks != allowsDocumentLinks
        // Capture before the coordinator's last* fields are overwritten below.
        // `docSourceChanged` = the document content actually changed (a reload).
        // `sourceChanged` additionally covers a textColor restyle, which must rebuild
        // the attributed string (color is baked in) and recompute badges (relayout) —
        // but must NOT re-fire the scroll anchor, or a theme switch would jump the
        // user back to a stale pendingScrollAnchor left over from the last reload.
        // String equality hides normalization-only rewrites that change source offsets.
        // ponytail: O(source bytes) per update; use a byte-aware revision if UI profiling warrants it.
        let docSourceChanged = !(context.coordinator.lastSource?.utf8.elementsEqual(doc.source.utf8) ?? false)
        // The index term is not redundant with the source: a refresh can
        // reproduce an identical source under a changed index, and skipping the
        // rebuild there would leave `lastDoc` and the heading attributes stale.
        // `lastSectionIndex != sectionIndex` runs on EVERY pass, including a
        // per-selection-event one, and the index carries a section per changed
        // file. It stays near-free only because the same `@State` instance is
        // handed down each pass, so Array's buffer-identity fast path settles it
        // without touching an element. Upgrade path if the index is ever rebuilt
        // per render: give it a generation stamp and compare that instead.
        let foldChanged =
            context.coordinator.lastCollapsedSections != collapsedSections
            || context.coordinator.lastSectionIndex != sectionIndex
        let highlightChanged = context.coordinator.lastHighlightColor != highlightColor
        let sourceChanged =
            docSourceChanged || textColorChanged || linkBaseChanged || documentLinkPolicyChanged
            || foldChanged
        let hiddenChanged = context.coordinator.lastHiddenAnnotationIDs != hiddenAnnotationIDs
        var didReplaceTextStorage = false
        var didIncrementallyEditFoldStorage = false
        var didUpdateAnnotationVisibility = false
        var didDeferSourceUpdate = false
        var foldViewportAnchor: Int? = nil
        if sourceChanged {
            // What is actually laid out. `doc` stays the identity/annotation
            // source: folding changes neither `source` nor the annotation set.
            // Computed here, not per pass: every consumer is in this branch, and
            // a selection change during a drag must not pay for a whole fold.
            let displayDoc = Self.foldedDocument(
                doc, index: sectionIndex, collapsed: collapsedSections)
            let attr = attributedString(for: displayDoc)
            // Apply highlight backgrounds before setting the text storage.
            // applyHighlights mutates attr in place — no characters inserted.
            // Always wrap in a fresh NSMutableAttributedString so coordinator.currentAttr
            // and the value we hand to textStorage are guaranteed to be the same instance.
            let mutableAttr = NSMutableAttributedString(attributedString: attr)
            MarkdownAttributedStringBuilder.applyHighlights(
                mutableAttr,
                highlightColor: highlightColor,
                resolvedIDs: doc.resolvedAnnotationIDs
            )
            let selectedRange = textView.selectedRange()
            let canPreserveSelection = TextStorageSelectionPreservation.canPreserve(
                selection: selectedRange,
                current: textView.textStorage ?? NSAttributedString(),
                replacement: mutableAttr
            )
            let shouldDeferSourceUpdate =
                docSourceChanged && protectsSelectionDuringSourceUpdates
                && selectedRange.length > 0 && !canPreserveSelection

            if shouldDeferSourceUpdate {
                didDeferSourceUpdate = true
                // No rebuild this pass, so nothing consumes the offset a heading
                // click just recorded; keeping it would re-anchor a later,
                // unrelated fold to a stale scroll position.
                context.coordinator.pendingSectionReanchor = nil
                context.coordinator.publishSourceUpdateDeferred()
            } else {
                let preservedRange: NSRange?
                if foldChanged {
                    // A fold moves every offset below it, so the old UTF-16
                    // range has to be transformed rather than reused. The
                    // transform is arithmetic over the SAME base document, so a
                    // pass that also reloaded the source, or re-derived the
                    // index, has no old geometry to transform and clears
                    // instead.
                    let sameBase =
                        !docSourceChanged && context.coordinator.lastSectionIndex == sectionIndex
                    preservedRange =
                        sameBase
                        ? Self.preservedSelectionRange(
                            selectedRange,
                            in: doc,
                            index: sectionIndex,
                            from: context.coordinator.lastCollapsedSections,
                            to: collapsedSections,
                            replacementLength: mutableAttr.length
                        )
                        : NSRange(location: 0, length: 0)
                } else {
                    preservedRange =
                        selectedRange.length > 0
                            && (!docSourceChanged || protectsSelectionDuringSourceUpdates)
                            && canPreserveSelection
                        ? selectedRange : nil
                }
                // A fold with no heading anchor (Collapse All, or a remount into
                // a different collapsed set) still has to keep the viewport put.
                if foldChanged, context.coordinator.pendingSectionReanchor == nil {
                    foldViewportAnchor = context.coordinator.scrollAnchorSourceOffset()
                }
                let canIncrementallyEditFold =
                    foldChanged
                    && !docSourceChanged
                    && !textColorChanged
                    && !linkBaseChanged
                    && !documentLinkPolicyChanged
                    && !highlightChanged
                    && context.coordinator.lastSectionIndex == sectionIndex
                if canIncrementallyEditFold,
                    let sectionIndex,
                    let edit = Self.foldTextEdit(
                        in: doc,
                        index: sectionIndex,
                        from: context.coordinator.lastCollapsedSections,
                        to: collapsedSections
                    )
                {
                    didIncrementallyEditFoldStorage = context.coordinator.replaceTextStorageForFold(
                        mutableAttr,
                        edit: edit,
                        in: textView,
                        preserving: preservedRange
                    )
                }
                if !didIncrementallyEditFoldStorage {
                    context.coordinator.replaceTextStorage(
                        mutableAttr,
                        in: textView,
                        preserving: preservedRange
                    )
                    // INT-687: a fresh storage carries no tailIndent — rewrap + resize now.
                    context.coordinator.noteStorageReplaced()
                }
                didReplaceTextStorage = true
                context.coordinator.lastSource = doc.source
                context.coordinator.lastTextColor = textColor
                context.coordinator.lastTerminalBackground = terminalBackground
                context.coordinator.lastRelativeLinkBaseURL = relativeLinkBaseURL
                context.coordinator.lastRemoteDocumentLinkIdentity = remoteDocumentLinkIdentity
                context.coordinator.lastAllowsDocumentLinks = allowsDocumentLinks
                context.coordinator.lastCollapsedSections = collapsedSections
                context.coordinator.lastSectionIndex = sectionIndex
                // The folded document, deliberately: run geometry for selection
                // mapping and for both scroll-anchor helpers must describe what
                // is on screen. `scrollAnchorSourceOffset()` therefore captures
                // against the folded runs, and the tab-switch restore replays it
                // against the same collapsed set from `DocumentTabMemory`, so a
                // captured offset always lands on a visible run.
                context.coordinator.lastDoc = displayDoc
                if !context.coordinator.updateAnnotationVisibility(
                    in: textView,
                    hiddenIDs: hiddenAnnotationIDs,
                    resettingExistingOverrides: true
                ) {
                    // TextKit 1 fallback: bake visibility into the storage.
                    MarkdownAttributedStringBuilder.applyHighlights(
                        mutableAttr,
                        highlightColor: highlightColor,
                        resolvedIDs: doc.resolvedAnnotationIDs,
                        hiddenIDs: hiddenAnnotationIDs
                    )
                    context.coordinator.replaceTextStorage(
                        mutableAttr,
                        in: textView,
                        preserving: preservedRange
                    )
                    context.coordinator.noteStorageReplaced()
                    didIncrementallyEditFoldStorage = false
                }
                context.coordinator.sourceUpdateDidApply()
                context.coordinator.publishSelectionState(in: textView)

                // Source-anchored scroll — only on a real content reload, never on
                // a textColor-only restyle (which would re-apply a stale anchor).
                //
                // A pass that reloads AND folds has two claims on the viewport.
                // The clicked heading wins: this anchor lands a runloop later and
                // would otherwise override the re-anchor performed synchronously
                // below (review).
                let foldOwnsViewport =
                    foldChanged && context.coordinator.pendingSectionReanchor != nil
                if docSourceChanged, !foldOwnsViewport, let anchor = scrollAnchorOffset {
                    DispatchQueue.main.async {
                        context.coordinator.scrollToSourceOffset(anchor)
                    }
                }
            }
        } else if highlightChanged {
            // A theme/accent change updates the stored base colors. This is rare;
            // visibility changes below stay entirely in TextKit 2's rendering layer.
            if let mutableAttr = context.coordinator.currentAttr {
                if context.coordinator.updateBaseAnnotationHighlights(
                    in: textView,
                    highlightColor: highlightColor,
                    resolvedIDs: doc.resolvedAnnotationIDs
                ) {
                    didUpdateAnnotationVisibility = context.coordinator.updateAnnotationVisibility(
                        in: textView,
                        hiddenIDs: hiddenAnnotationIDs,
                        resettingExistingOverrides: true
                    )
                } else {
                    // Defensive recovery for an unexpected coordinator/storage
                    // mismatch. Preserve the established full-replacement path.
                    MarkdownAttributedStringBuilder.applyHighlights(
                        mutableAttr,
                        highlightColor: highlightColor,
                        resolvedIDs: doc.resolvedAnnotationIDs,
                        hiddenIDs: hiddenAnnotationIDs
                    )
                    let selectedRange = textView.selectedRange()
                    context.coordinator.replaceTextStorage(
                        mutableAttr,
                        in: textView,
                        preserving: selectedRange.length > 0 ? selectedRange : nil
                    )
                    didReplaceTextStorage = true
                    context.coordinator.noteStorageReplaced()
                }
                context.coordinator.publishSelectionState(in: textView)
            }
        } else if hiddenChanged {
            if context.coordinator.updateAnnotationVisibility(
                in: textView,
                hiddenIDs: hiddenAnnotationIDs
            ) {
                didUpdateAnnotationVisibility = true
            } else if let mutableAttr = context.coordinator.currentAttr {
                // TextKit 1 fallback retains the established replacement path.
                MarkdownAttributedStringBuilder.applyHighlights(
                    mutableAttr,
                    highlightColor: highlightColor,
                    resolvedIDs: doc.resolvedAnnotationIDs,
                    hiddenIDs: hiddenAnnotationIDs
                )
                let selectedRange = textView.selectedRange()
                context.coordinator.replaceTextStorage(
                    mutableAttr,
                    in: textView,
                    preserving: selectedRange.length > 0 ? selectedRange : nil
                )
                didReplaceTextStorage = true
                context.coordinator.noteStorageReplaced()
                context.coordinator.publishSelectionState(in: textView)
            }
        }
        if didReplaceTextStorage { documentSearch?.documentChanged() }
        if !didDeferSourceUpdate {
            context.coordinator.lastHighlightColor = highlightColor
            context.coordinator.lastHiddenAnnotationIDs = hiddenAnnotationIDs
        }
        // Fix 3: push finalization callback + mark-touch guard to coordinator every update.
        context.coordinator.onSelectionFinalized = onSelectionFinalized
        context.coordinator.onSelectionChanged = onSelectionChanged
        context.coordinator.onSourceUpdateDeferred = onSourceUpdateDeferred
        context.coordinator.selectionTouchesMark = selectionTouchesMark
        context.coordinator.annotationsInteractive = annotationsInteractive
        context.coordinator.onOpenDocumentLink = onOpenDocumentLink
        context.coordinator.onSectionToggled = onSectionToggled

        // The sticky header repeats a heading row, so it takes the same
        // surface, body and diff hues the document itself is drawn with.
        if sectionIndex != nil {
            context.coordinator.installStickyHeaderIfNeeded(in: scrollView)
        }
        if let header = context.coordinator.stickyHeader {
            let palette = MarkdownAttributedStringBuilder.DiffPalette(
                terminalBackground: terminalBackground)
            header.backgroundColor = terminalBackground ?? .windowBackgroundColor
            header.titleColor = textColor ?? .labelColor
            header.addedColor = palette.added
            header.removedColor = palette.removed
            header.ruleColor = hairlineColor
            header.contentInset = textView.textContainerInset.width
        }

        // Re-register the capture closure on every update pass.
        onRegisterScrollAnchorCapture?(
            { [weak coordinator = context.coordinator] in
                coordinator?.scrollAnchorSourceOffset()
            },
            { [weak coordinator = context.coordinator] offset in
                coordinator?.scrollToSourceOffset(offset) ?? false
            }
        )

        // Reposition and update callbacks on the badge overlay.
        // The overlay autoresizes with the text view's bounds (it's a subview), so we
        // don't reset its frame here. Its space == the text view's flipped space.
        if let overlay = context.coordinator.badgeOverlay {
            overlay.annotationsInteractive = annotationsInteractive
            overlay.onPillClicked = onPillClicked
            overlay.onAddPillClicked = onAddPillClicked

            // Section chrome inputs must be set before updateBadges — it reads
            // them to resolve the heading rows. The per-section dictionaries and
            // the palette are rebuilt only on a replace: every input that can
            // change them forces one, so a selection-only pass skips the work.
            if didReplaceTextStorage {
                overlay.sectionCounts = sectionIndex.map { index in
                    Dictionary(
                        uniqueKeysWithValues: index.sections.map {
                            ($0.key, ($0.added, $0.removed))
                        })
                }
                overlay.sectionTitles =
                    sectionIndex.map { index in
                        Dictionary(uniqueKeysWithValues: index.sections.map { ($0.key, $0.title) })
                    } ?? [:]
                overlay.foldableKeys =
                    sectionIndex.map { Set($0.sections.filter(\.isFoldable).map(\.key)) } ?? []
                let palette = MarkdownAttributedStringBuilder.DiffPalette(
                    terminalBackground: terminalBackground)
                overlay.addedCountColor = palette.added
                overlay.removedCountColor = palette.removed
                overlay.hunkRuleColor = hairlineColor
                overlay.chevronColor = base
            }
            overlay.collapsedSections = collapsedSections
            overlay.onSectionToggled = { [weak coordinator = context.coordinator] key in
                coordinator?.handleSectionToggle(key)
            }

            // Recompute badge positions only when the text was re-laid-out this pass
            // (source/textColor rebuild or highlight re-apply — both setAttributedString).
            // A selection-only update doesn't move any glyphs, so skipping the full
            // ensureLayout pass here avoids forcing a whole-document layout per selection
            // event; the add-pill below still follows the selection on every update.
            // Fix (INT-562 Bug 2): after setAttributedString, TextKit 2 has scheduled but
            // not yet completed layout. glyphTrailingRectInTextView uses firstRect(for:),
            // which depends on finalized layout — if called too early it returns .zero and
            // the pill is skipped. Force a layout pass first so the pill positions are
            // correct, then dispatch an async recompute for layout that settles afterward.
            if didReplaceTextStorage, let attr = context.coordinator.currentAttr {
                // Guard the layout-manager unwrap: a `!` in the argument is evaluated
                // before `?.` can short-circuit, so a TextKit-1 fallback (nil layout
                // manager) would crash. Bind it once instead.
                if !didIncrementallyEditFoldStorage,
                    let layoutManager = textView.textLayoutManager
                {
                    layoutManager.ensureLayout(for: layoutManager.documentRange)
                }
                // Badge ordinals for VoiceOver ("Comment 2") come from the doc's
                // span-annotation order, matching the popover's display number.
                // One O(n) pass — displayNumber(for:) rescans per call, and a
                // loop of it went quadratic (review).
                overlay.updateBadges(
                    attr: attr,
                    textView: textView,
                    displayNumbers: Self.spanDisplayNumbers(in: context.coordinator.lastDoc),
                    hiddenIDs: context.coordinator.lastHiddenAnnotationIDs
                )

                // Both restores need the chrome/geometry updateBadges just
                // produced. The clicked heading wins over the viewport anchor;
                // only one of the two is ever set.
                if foldChanged {
                    context.coordinator.reanchorAfterFold()
                    if let foldViewportAnchor {
                        context.coordinator.scrollToSourceOffset(foldViewportAnchor)
                    }
                }
                context.coordinator.updateStickyHeader()

                // Async pass: catches layout that completes after this SwiftUI update
                // cycle. Task @MainActor keeps actor isolation so capturing the
                // non-Sendable views is fine (they're held by the view tree for the
                // task's ~1-frame lifetime). Read attr and doc from the coordinator AT
                // FIRE TIME, not from schedule-time captures: a reload can swap the
                // text storage in between, and unioning mark ranges from a stale attr
                // against the new layout places pills on text that moved (review).
                let coordinator = context.coordinator
                Task { @MainActor in
                    guard let currentAttr = coordinator.currentAttr else { return }
                    overlay.updateBadges(
                        attr: currentAttr,
                        textView: textView,
                        displayNumbers: Self.spanDisplayNumbers(in: coordinator.lastDoc),
                        // From the coordinator, like attr/doc — a schedule-time
                        // capture could pair the newest document with an older
                        // visibility filter when updates land back-to-back.
                        hiddenIDs: coordinator.lastHiddenAnnotationIDs
                    )
                    coordinator.updateStickyHeader()
                }
            } else if didUpdateAnnotationVisibility,
                let attr = context.coordinator.currentAttr
            {
                // Visibility does not move glyphs, so cached layout is already
                // authoritative. Only filter/recreate annotation pills; table
                // geometry is unchanged and need not be rescanned.
                overlay.updateBadges(
                    attr: attr,
                    textView: textView,
                    displayNumbers: Self.spanDisplayNumbers(in: context.coordinator.lastDoc),
                    hiddenIDs: context.coordinator.lastHiddenAnnotationIDs,
                    updatesTableBorders: false
                )
            }

            // Compute add pill position from the trailing edge of the current selection,
            // in text-view (== overlay) space. Suppressed when the selection overlaps an
            // existing mark, or when there is no selection / no window yet.
            // Also require the selection to map to a valid single-cell/single-block
            // source span. A cross-cell (or cross-block) drag is rejected by
            // sourceSpan → nil; without this guard the add pill would still appear and
            // then do nothing when clicked, since the compose flow has no span to wrap.
            let selRange = textView.selectedRange()
            let hasValidSpan: Bool = {
                guard selRange.length > 0, let doc = context.coordinator.lastDoc else { return false }
                let utf16 = selRange.location..<(selRange.location + selRange.length)
                return SelectionSourceMapping.sourceSpan(forSelectedUTF16: utf16, in: doc) != nil
            }()
            // window != nil: firstRect(forCharacterRange:) needs a materialized
            // window; without one the rect converts to nil anyway, so skip the
            // screen-coordinate round-trip on this hot idempotent path.
            if !selectionTouchesMark, hasValidSpan, textView.window != nil {
                let trailingRect = CommentBadgeOverlay.glyphTrailingRectInTextView(
                    lastCharOf: selRange, in: textView
                )
                overlay.updateAddPill(trailingRect: trailingRect)
            } else {
                overlay.updateAddPill(trailingRect: nil)
            }
        }
    }
}

extension MarkdownTextView {
    /// 1-based badge ordinals by document order among span annotations,
    /// matching the popover's display number.
    fileprivate static func spanDisplayNumbers(in doc: RenderedDocument?) -> [String: Int] {
        guard let doc else { return [:] }
        var numbers: [String: Int] = [:]
        var nextOrdinal = 1
        for annotation in doc.annotations where annotation.anchor == .span {
            numbers[annotation.id] = nextOrdinal
            nextOrdinal += 1
        }
        return numbers
    }
}

// MARK: - MarkdownTextViewCoordinator

@MainActor
final class MarkdownTextViewCoordinator: NSObject, NSTextViewDelegate {
    @Binding var selectedSourceSpan: Range<Int>?

    /// Cache to avoid rebuilding the attributed string on every SwiftUI pass.
    var lastSource: String? = nil
    var lastDoc: RenderedDocument? = nil
    var lastHighlightColor: NSColor? = nil
    var lastHiddenAnnotationIDs: Set<String> = []
    var lastTextColor: NSColor? = nil
    var lastTerminalBackground: NSColor? = nil
    var lastRelativeLinkBaseURL: URL? = nil
    var lastRemoteDocumentLinkIdentity: ResourceIdentity? = nil
    var lastAllowsDocumentLinks: Bool? = nil
    var currentAttr: NSMutableAttributedString? = nil
    private var textStorageRevision = 0
    private var adoptedAttributeRevision: Int? = nil

    // Rendered-text view and badge overlay.
    weak var textView: NSTextView? = nil
    weak var badgeOverlay: CommentBadgeOverlay? = nil

    // Fix 3 (INT-562): auto-present compose popover on finalized selection.
    var onSelectionFinalized: ((Range<Int>, NSRect, NSTextView) -> Void)? = nil
    var onSelectionChanged: ((Bool) -> Void)? = nil
    var onSourceUpdateDeferred: (() -> Void)? = nil
    var selectionTouchesMark: Bool = false
    var annotationsInteractive = true

    // INT-748 PR2: document links inherit the host tab's terminal association.
    var onOpenDocumentLink: ((URL) -> Void)? = nil

    // Branch-changes folding.
    var lastCollapsedSections: Set<String> = []
    var lastSectionIndex: BranchDiffSectionIndex? = nil
    var onSectionToggled: ((String) -> Void)? = nil
    /// Set at click time, consumed by the rebuild the toggle triggers.
    var pendingSectionReanchor: (key: String, offsetFromTop: CGFloat)? = nil

    func handleSectionToggle(_ key: String) {
        if let textView, let overlay = badgeOverlay,
            let chrome = overlay.sectionChrome.first(where: { $0.key == key }),
            let clip = textView.enclosingScrollView?.contentView
        {
            pendingSectionReanchor = (key, chrome.rowRect.minY - clip.bounds.minY)
        }
        onSectionToggled?(key)
    }

    // Sticky section header.
    weak var stickyHeader: BranchDiffStickyHeaderView? = nil

    /// Built on the first update pass that carries a section index, not in
    /// `makeNSView`: plain Markdown panes need no header or clipping.
    /// The scroll view retains the header, so the weak reference suffices.
    func installStickyHeaderIfNeeded(in scrollView: NSScrollView) {
        guard stickyHeader == nil else { return }
        // A sibling of the clip view rather than a document subview, so it does
        // not scroll with the text.
        //
        // Step 0 finding: NSScrollView.isFlipped is unconditionally TRUE on
        // macOS 15 (it does not track the document view — an unflipped or absent
        // document view reports the same), so the scroll view's own space has y
        // growing DOWNWARD and the top edge at `clip.frame.minY`. The clip view
        // is flipped only because its document is.
        let header = BranchDiffStickyHeaderView(
            frame: NSRect(
                origin: .zero,
                size: NSSize(
                    width: scrollView.contentSize.width,
                    height: BranchDiffStickyHeaderView.height)))
        header.onActivate = { [weak self] key in self?.activateStickyHeader(key) }
        stickyHeader = header
        scrollView.addSubview(header, positioned: .above, relativeTo: scrollView.contentView)
        // A pushed-out header sits partly above the clip's top edge, and the
        // scroll view does not clip by default — without this it would draw over
        // the annotation bar above the pane.
        scrollView.clipsToBounds = true
    }
    /// Heading row geometry, rebuilt only when the chrome changes. The bounds
    /// notification fires per scroll frame, so `updateStickyHeader` must not
    /// rebuild this itself.
    private var cachedSectionRows: [(minY: CGFloat, maxY: CGFloat)] = []

    func sectionChromeDidChange() {
        cachedSectionRows =
            badgeOverlay?.sectionChrome.map { ($0.rowRect.minY, $0.rowRect.maxY) } ?? []
        updateStickyHeader()
    }

    /// Not coalesced onto the next runloop turn, unlike the frame observer: a
    /// pinned header that lags the scroll by a turn visibly jitters.
    @objc func clipViewBoundsDidChange(_ notification: Notification) {
        scheduleViewportCheck()
        guard stickyHeader != nil else { return }
        if let clip = notification.object as? NSClipView, clip.bounds.origin.x != lastClipOriginX {
            lastClipOriginX = clip.bounds.origin.x
            // The counts badges are pinned to the clip's trailing edge while the
            // overlay scrolls with the document, so a horizontal scroll blits
            // them out of the pane unless the heading rows redraw. Invalidating
            // the whole overlay rather than the union of visible heading rows:
            // AppKit intersects the dirty rect with the visible rect before
            // calling draw(_:), so the drawn work is the same either way, for
            // one line instead of a rect walk.
            badgeOverlay?.needsDisplay = true
        }
        updateStickyHeader()
    }

    private var viewportCheckScheduled = false
    private var refreshAfterLiveScroll = false

    @objc func didEndLiveScroll(_ notification: Notification) {
        // A valid range alone cannot tell us whether AppKit has installed
        // the corresponding drawing surfaces. Refresh once when scrolling stops.
        refreshAfterLiveScroll = true
        scheduleViewportCheck()
    }

    private func scheduleViewportCheck() {
        guard !viewportCheckScheduled else { return }
        viewportCheckScheduled = true
        // Bounds changes also arrive inside layout. Let AppKit finish its own
        // viewport pass, then check only the final position of the clip.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                defer {
                    self.viewportCheckScheduled = false
                    self.refreshAfterLiveScroll = false
                }
                self.refreshVisibleTextIfNeeded()
            }
        }
    }

    private func refreshVisibleTextIfNeeded() {
        guard let textView, textView.window != nil,
            let manager = textView.textLayoutManager, !manager.documentRange.isEmpty
        else { return }
        let visible = textView.visibleRect
        guard !visible.isEmpty else { return }
        let origin = textView.textContainerOrigin
        let bounds = visible.offsetBy(dx: -origin.x, dy: -origin.y)
        let viewport = manager.textViewportLayoutController
        // On long jumps TextKit can lose the viewport even though the
        // document has settled layout. Repair only the visible fragments,
        // keeping the existing storage, selection, badges and scroll origin.
        guard
            refreshAfterLiveScroll || viewport.viewportRange?.isEmpty != false
                || !viewport.viewportBounds.intersects(bounds)
        else { return }
        manager.ensureLayout(for: bounds)
        viewport.layoutViewport()
        textView.setNeedsDisplay(visible)
    }

    private var lastClipOriginX: CGFloat = 0

    func updateStickyHeader() {
        guard let header = stickyHeader, let textView, let overlay = badgeOverlay,
            let scrollView = textView.enclosingScrollView
        else { return }
        let chrome = overlay.sectionChrome
        let clip = scrollView.contentView
        guard !chrome.isEmpty, chrome.count == cachedSectionRows.count,
            let placement = BranchDiffStickyHeaderView.placement(
                visibleTop: clip.bounds.minY,
                rows: cachedSectionRows,
                headerHeight: BranchDiffStickyHeaderView.height)
        else {
            header.model = nil
            overlay.pinnedSectionKey = nil
            return
        }
        let section = chrome[placement.index]
        let model = BranchDiffStickyHeaderView.Model(
            key: section.key, title: section.title, added: section.added,
            removed: section.removed, collapsed: section.collapsed,
            foldable: section.foldable)
        if header.model != model { header.model = model }
        overlay.pinnedSectionKey = section.key
        // The scroll view's own space is FLIPPED (see installStickyHeaderIfNeeded): its top edge
        // is `clip.frame.minY` and y grows downward, so a `pushOffset` of ≤ 0
        // ("move up") is added, not subtracted.
        let frame = NSRect(
            x: clip.frame.minX,
            y: clip.frame.minY + placement.pushOffset,
            width: clip.frame.width,
            height: BranchDiffStickyHeaderView.height)
        if header.frame != frame { header.frame = frame }
    }

    func returnFocusFromPinnedHeadingIfNeeded() {
        guard let textView else { return }
        let header = stickyHeader
        guard
            textView.window?.firstResponder === header
                || header?.isAccessibilityFocused() == true
        else { return }
        textView.window?.makeFirstResponder(textView)
        textView.setAccessibilityFocused(true)
        NSAccessibility.post(element: textView, notification: .focusedUIElementChanged)
    }

    func activateStickyHeader(_ key: String) {
        guard let textView, let overlay = badgeOverlay,
            let chrome = overlay.sectionChrome.first(where: { $0.key == key }),
            let scrollView = textView.enclosingScrollView
        else { return }
        returnFocusFromPinnedHeadingIfNeeded()
        let x = scrollView.contentView.bounds.origin.x
        textView.scroll(NSPoint(x: x, y: max(0, chrome.rowRect.minY - 4)))
        // A fence-less section has nothing to fold, so its pinned header is
        // navigation only — toggling would flip the chevron and pay a rebuild
        // for a fold that never happens.
        guard chrome.foldable else { return }
        handleSectionToggle(key)
    }

    /// After a fold rebuild, keep the toggled heading where it was on screen.
    func reanchorAfterFold() {
        guard let pending = pendingSectionReanchor, let textView, let overlay = badgeOverlay,
            let chrome = overlay.sectionChrome.first(where: { $0.key == pending.key }),
            let scrollView = textView.enclosingScrollView
        else {
            pendingSectionReanchor = nil
            return
        }
        pendingSectionReanchor = nil
        let x = scrollView.contentView.bounds.origin.x
        textView.scroll(NSPoint(x: x, y: max(0, chrome.rowRect.minY - pending.offsetFromTop)))
    }

    init(selectedSourceSpan: Binding<Range<Int>?>) {
        self._selectedSourceSpan = selectedSourceSpan
    }

    // MARK: - Wide-table overflow (INT-687)

    /// Wrap width last applied to prose paragraphs. Nil forces a full pass —
    /// set whenever the text storage is replaced, because a fresh storage's
    /// paragraph styles carry no `tailIndent`.
    private var lastProseWrapWidth: CGFloat? = nil
    private var geometryPassScheduled = false

    private var isReplacingTextStorage = false
    private var hasPublishedDeferredSourceUpdate = false
    private var pendingSelectionPublication: (sourceSpan: Range<Int>?, hasSelection: Bool)? = nil
    private var selectionPublicationScheduled = false
    private var lastPublishedSelectionState: Bool? = nil

    func replaceTextStorage(
        _ replacement: NSAttributedString,
        in textView: NSTextView,
        preserving selectedRange: NSRange?
    ) {
        isReplacingTextStorage = true
        textView.textStorage?.setAttributedString(replacement)
        textStorageRevision &+= 1
        currentAttr =
            (replacement as? NSMutableAttributedString)
            ?? NSMutableAttributedString(attributedString: replacement)
        adoptedAttributeRevision = textStorageRevision
        if let selectedRange {
            textView.setSelectedRange(selectedRange)
        }
        isReplacingTextStorage = false
    }

    /// Applies one fold as a local TextKit edit. The replacement is still
    /// built in full because it is the coordinator's authoritative attributes,
    /// but the live storage only invalidates the section whose visibility
    /// changed. Returns false without mutating when the edit plan cannot describe
    /// the current and replacement strings, so the caller can use the ordinary
    /// whole-document replacement path.
    func replaceTextStorageForFold(
        _ replacement: NSMutableAttributedString,
        edit: MarkdownTextView.FoldTextEdit,
        in textView: NSTextView,
        preserving selectedRange: NSRange?
    ) -> Bool {
        guard let storage = textView.textStorage,
            edit.currentRange.location >= 0,
            edit.currentRange.length >= 0,
            NSMaxRange(edit.currentRange) <= storage.length,
            edit.replacementRange.location >= 0,
            edit.replacementRange.length >= 0,
            NSMaxRange(edit.replacementRange) <= replacement.length
        else { return false }
        let expectedLength =
            storage.length + edit.replacementRange.length - edit.currentRange.length
        guard expectedLength == replacement.length else { return false }
        if edit.replacementRange.length > 0, lastProseWrapWidth == nil {
            return false
        }

        isReplacingTextStorage = true
        let inserted = NSMutableAttributedString(
            attributedString: replacement.attributedSubstring(from: edit.replacementRange))
        storage.beginEditing()
        storage.replaceCharacters(in: edit.currentRange, with: inserted)
        if let width = lastProseWrapWidth {
            applyProseWrapWidth(
                to: storage, in: textView, width: width,
                editedRange: edit.replacementRange)
        }
        storage.endEditing()
        textStorageRevision &+= 1
        currentAttr = replacement
        adoptedAttributeRevision = textStorageRevision
        if let selectedRange {
            textView.setSelectedRange(selectedRange)
        }
        isReplacingTextStorage = false

        updateDocumentGeometryAfterFold(in: textView)
        return true
    }

    private func hasAdoptedCurrentAttributes(in textView: NSTextView) -> Bool {
        guard let currentAttr else { return false }
        return adoptedAttributeRevision == textStorageRevision
            && currentAttr.length == textView.textStorage?.length
    }

    /// Updates stored highlight colors without replacing the live text storage.
    /// Paragraph wrapping and selection therefore remain intact on theme changes.
    func updateBaseAnnotationHighlights(
        in textView: NSTextView,
        highlightColor: NSColor,
        resolvedIDs: Set<String>
    ) -> Bool {
        guard let currentAttr,
            let storage = textView.textStorage,
            hasAdoptedCurrentAttributes(in: textView)
        else { return false }

        MarkdownAttributedStringBuilder.applyHighlights(
            currentAttr,
            highlightColor: highlightColor,
            resolvedIDs: resolvedIDs
        )
        MarkdownAttributedStringBuilder.applyHighlights(
            storage,
            highlightColor: highlightColor,
            resolvedIDs: resolvedIDs
        )
        return true
    }

    /// Hides highlights through TextKit 2 rendering overrides. These attributes
    /// sit above the backing store and do not invalidate paragraph layout.
    func installAnnotationVisibilityValidator(in textView: NSTextView) {
        guard let layoutManager = textView.textLayoutManager else { return }
        layoutManager.renderingAttributesValidator = { [weak self, weak textView] layoutManager, fragment in
            guard let self, let textView else { return }
            self.validateAnnotationVisibility(
                in: textView,
                layoutManager: layoutManager,
                fragment: fragment
            )
        }
    }

    func updateAnnotationVisibility(
        in textView: NSTextView,
        hiddenIDs: Set<String>,
        resettingExistingOverrides: Bool = false
    ) -> Bool {
        guard let currentAttr,
            let layoutManager = textView.textLayoutManager,
            let contentStorage = textView.textContentStorage,
            hasAdoptedCurrentAttributes(in: textView)
        else { return false }

        let changedIDs: Set<String>
        if resettingExistingOverrides {
            layoutManager.removeRenderingAttribute(
                .backgroundColor,
                for: layoutManager.documentRange
            )
            changedIDs = hiddenIDs
        } else {
            changedIDs = lastHiddenAnnotationIDs.symmetricDifference(hiddenIDs)
        }
        lastHiddenAnnotationIDs = hiddenIDs
        guard !changedIDs.isEmpty else { return true }

        currentAttr.enumerateAttribute(
            .markID,
            in: NSRange(location: 0, length: currentAttr.length),
            options: []
        ) { value, range, _ in
            guard let markID = value as? String,
                changedIDs.contains(markID),
                let start = contentStorage.location(
                    contentStorage.documentRange.location,
                    offsetBy: range.location
                ),
                let end = contentStorage.location(start, offsetBy: range.length),
                let textRange = NSTextRange(location: start, end: end)
            else { return }
            if hiddenIDs.contains(markID) {
                layoutManager.setRenderingAttributes(
                    [.backgroundColor: NSNull()],
                    for: textRange
                )
            } else {
                layoutManager.removeRenderingAttribute(
                    .backgroundColor,
                    for: textRange
                )
            }
        }
        return true
    }

    private func validateAnnotationVisibility(
        in textView: NSTextView,
        layoutManager: NSTextLayoutManager,
        fragment: NSTextLayoutFragment
    ) {
        guard !lastHiddenAnnotationIDs.isEmpty,
            let currentAttr,
            let contentStorage = textView.textContentStorage,
            hasAdoptedCurrentAttributes(in: textView)
        else { return }

        let documentStart = contentStorage.documentRange.location
        let start = contentStorage.offset(
            from: documentStart,
            to: fragment.rangeInElement.location
        )
        let end = contentStorage.offset(
            from: documentStart,
            to: fragment.rangeInElement.endLocation
        )
        guard start >= 0, end > start, start < currentAttr.length else { return }
        let fragmentRange = NSRange(
            location: start,
            length: min(end, currentAttr.length) - start
        )

        currentAttr.enumerateAttribute(.markID, in: fragmentRange, options: []) { value, range, _ in
            guard let markID = value as? String,
                self.lastHiddenAnnotationIDs.contains(markID),
                let rangeStart = contentStorage.location(documentStart, offsetBy: range.location),
                let rangeEnd = contentStorage.location(rangeStart, offsetBy: range.length),
                let textRange = NSTextRange(location: rangeStart, end: rangeEnd)
            else { return }
            layoutManager.setRenderingAttributes(
                [.backgroundColor: NSNull()],
                for: textRange
            )
        }
    }

    func publishSourceUpdateDeferred() {
        guard !hasPublishedDeferredSourceUpdate else { return }
        hasPublishedDeferredSourceUpdate = true
        let callback = onSourceUpdateDeferred
        DispatchQueue.main.async {
            callback?()
        }
    }

    func sourceUpdateDidApply() {
        hasPublishedDeferredSourceUpdate = false
    }

    /// Call after every `textStorage.setAttributedString`: rewraps prose and
    /// resizes the text view for the new content.
    func noteStorageReplaced() {
        lastProseWrapWidth = nil
        updateDocumentGeometry()
    }

    @objc func clipViewFrameDidChange(_ notification: Notification) {
        // Coalesce to the next runloop turn: clip frames also change as a
        // layout side-effect (scroller show/hide), and mutating textStorage
        // inside a layout pass would be reentrant. The hop also batches a
        // live-resize burst of frame changes into one geometry pass.
        guard !geometryPassScheduled else { return }
        geometryPassScheduled = true
        // RunLoop.perform, not DispatchQueue.main.async: identical next-turn
        // main-thread semantics, but runloop blocks also drain inside nested
        // runloop spins (live window-resize tracking via .common, and the
        // headless test harness), where queued main-queue blocks would starve
        // behind the block that is currently running.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Reset AFTER the pass: setFrameSize inside it can synchronously
                // re-post frameDidChange (legacy scroller show/hide reclaims clip
                // width), and re-arming on that self-induced notification would
                // ping-pong between two wrap widths forever at the scroller
                // threshold. Swallowing it is safe — the pass just ran against the
                // final clip geometry of this runloop turn.
                self.updateDocumentGeometry()
                self.geometryPassScheduled = false
            }
        }
    }

    /// INT-687 wide-table overflow. The text container is infinite in both
    /// axes; prose wraps to the pane via per-paragraph `tailIndent` while
    /// table rows run to their natural tab-stop width. The text view's frame
    /// is then computed from actual layout usage — `max(clip width, widest
    /// line)` — so a wide table widens the document (horizontal scroller
    /// appears) and its removal shrinks it back. Nothing self-sizes, so
    /// repeated clip resizes converge in a single pass.
    func updateDocumentGeometry() {
        guard let textView,
            let scrollView = textView.enclosingScrollView,
            let layoutManager = textView.textLayoutManager,
            let storage = textView.textStorage
        else { return }
        // The wrap width derives from the SCROLL VIEW frame, not the clip:
        // clip width shrinks when a legacy vertical scroller appears, and the
        // rewrap itself changes document height (and therefore scroller
        // visibility) — deriving from the clip would make wrap width a
        // function of its own output and oscillate at the threshold. With a
        // stable basis the pass is a converging function of pane size; the
        // legacy allowance is reserved unconditionally so short documents
        // wrap a scroller's-width narrow rather than flicker.
        let scrollerAllowance: CGFloat =
            scrollView.scrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let wrapBasis = scrollView.frame.width - scrollerAllowance
        // A pass that changed no paragraph style cannot move any glyph, so
        // skip the full-document layout + measurement (a height-only resize
        // lands here every frame; forcing whole-doc layout would defeat
        // TextKit 2's incremental laziness on large documents).
        guard applyProseWrapWidth(to: storage, in: textView, clipWidth: wrapBasis) else {
            return
        }
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        resizeTextViewToLayoutUsage(textView, in: scrollView, layoutManager: layoutManager)
    }

    private func updateDocumentGeometryAfterFold(in textView: NSTextView) {
        guard let scrollView = textView.enclosingScrollView,
            let layoutManager = textView.textLayoutManager
        else { return }
        // A local edit preserves unaffected fragments, but usage bounds still
        // estimate the tail until layout has reached the end of the document.
        // Measure settled layout so the scroll extent reflects this fold.
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        resizeTextViewToLayoutUsage(textView, in: scrollView, layoutManager: layoutManager)
    }

    private func resizeTextViewToLayoutUsage(
        _ textView: NSTextView,
        in scrollView: NSScrollView,
        layoutManager: NSTextLayoutManager
    ) {
        let clip = scrollView.contentView
        let usage = layoutManager.usageBoundsForTextContainer
        let inset = textView.textContainerInset
        let size = NSSize(
            width: max(clip.bounds.width, usage.maxX + inset.width * 2),
            height: usage.maxY + inset.height * 2
        )
        if textView.frame.size != size {
            textView.setFrameSize(size)
        }
        updateStickyHeader()
    }

    /// Stamps `tailIndent` on every non-table paragraph so prose (including
    /// code blocks — their wrap behavior is unchanged from the width-tracking
    /// era) breaks at the pane edge inside the infinite container. Table-row
    /// paragraphs are left alone: their natural width IS the overflow.
    /// Returns whether anything could have changed (wrap width moved or the
    /// storage is fresh); false means no glyph moved and callers can skip
    /// re-measuring.
    func applyProseWrapWidth(
        to storage: NSMutableAttributedString, in textView: NSTextView, clipWidth: CGFloat
    ) -> Bool {
        // Floor of 80pt: at sliver pane widths the computed value would go
        // non-positive, and a tailIndent ≤ 0 means "distance from the trailing
        // margin" — the infinite container edge, i.e. no wrapping at all.
        let width = max(clipWidth - textView.textContainerInset.width * 2, 80)
        guard width != lastProseWrapWidth else { return false }
        lastProseWrapWidth = width
        applyProseWrapWidth(to: storage, in: textView, width: width)
        return true
    }

    private func applyProseWrapWidth(
        to storage: NSMutableAttributedString,
        in textView: NSTextView,
        width: CGFloat,
        editedRange: NSRange? = nil
    ) {
        // Empty storage has no paragraphs to stamp but still needs measuring:
        // a wide document replaced by an empty one must shrink the frame back,
        // and `lastProseWrapWidth == nil` (fresh storage) reaches here even
        // when the width itself didn't move.
        guard storage.length > 0 else { return }

        let ns = storage.string as NSString
        storage.beginEditing()
        // Fold edits start and end inside existing paragraphs. Resolve their
        // boundaries in live storage so heading reserves and separator styles
        // match a full rebuild, including a zero-length collapse.
        let paragraphs =
            editedRange.map { ns.paragraphRange(for: $0) }
            ?? NSRange(location: 0, length: ns.length)
        var location = paragraphs.location
        while location < NSMaxRange(paragraphs) {
            let paragraph = ns.paragraphRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(paragraph)
            guard paragraph.length > 0 else { break }
            // Check the whole paragraph for grid membership: a row can open
            // with a synthetic separator run that carries no grid attribute.
            var isTableRow = false
            storage.enumerateAttribute(.tableCellGrid, in: paragraph, options: []) { value, _, stop in
                if value != nil {
                    isTableRow = true
                    stop.pointee = true
                }
            }
            if isTableRow { continue }
            // A branch-changes file heading keeps the counts badge's strip
            // clear, so a long path wraps instead of running under it.
            let isSectionHeading =
                storage.attribute(.diffSectionKey, at: paragraph.location, effectiveRange: nil) != nil
            let paragraphWidth =
                isSectionHeading
                ? max(width - MarkdownAttributedStringBuilder.sectionHeadingTrailingReserve, 80)
                : width
            let existing =
                storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil)
                as? NSParagraphStyle
            // Copy-on-write: preserve whatever styling the paragraph already
            // carries and change only the wrap width.
            let style =
                (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            style.tailIndent = paragraphWidth
            storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
        storage.endEditing()
    }

    /// Called by `SelectionAwareTextView.mouseDown(with:)` after `super.mouseDown`'s
    /// internal tracking loop has finished (and the drag-selection is fully committed).
    /// Reads the now-stable `selectedRange()`, maps it to a source span, and fires
    /// `onSelectionFinalized` if the span doesn't touch an existing mark.
    ///
    /// Fix 1 (INT-562): we now reach here via `mouseDown` rather than `mouseUp`.
    /// NSTextView runs its drag-tracking loop entirely inside `mouseDown`, so
    /// `super.mouseDown` blocks until mouse-up. By the time it returns the selection
    /// is committed. The old `mouseUp` override was frequently never called for
    /// drag-selections because AppKit's internal tracking loop consumed the event.
    ///
    /// Fix 2 (INT-562): removed the early `guard !selectionTouchesMark` check. The
    /// `selectionTouchesMark` binding is pushed from SwiftUI and can lag behind by one
    /// update cycle — a fresh drag that doesn't touch any mark could still read a
    /// stale `true`. Instead we read the range, compute the span, and gate on the
    /// accurate, span-based `spanTouchesExistingMark` check only.
    @MainActor
    func handleSelectionFinished(in textView: NSTextView) {
        // Unlike selectionTouchesMark, this state is authoritative for whether
        // snapshot-backed annotation actions can run during a cached render gap.
        guard annotationsInteractive else { return }
        let range = textView.selectedRange()
        guard range.length > 0, let doc = lastDoc else { return }
        let utf16Range = range.location..<(range.location + range.length)
        guard let span = SelectionSourceMapping.sourceSpan(forSelectedUTF16: utf16Range, in: doc) else { return }
        // Use the accurate span-based mark check — don't rely on the potentially-lagging binding.
        if SelectionSourceMapping.spanTouchesExistingMark(span, in: doc) { return }
        // Fix 3 (INT-562): ensure layout before computing the trailing rect so
        // glyphTrailingRectInTextView doesn't return nil on a freshly-laid-out doc.
        if let layoutManager = textView.textLayoutManager {
            layoutManager.ensureLayout(for: layoutManager.documentRange)
        }
        // Compute trailing glyph rect for anchoring.
        let trailingRect: NSRect
        if let rect = CommentBadgeOverlay.glyphTrailingRectInTextView(lastCharOf: range, in: textView) {
            trailingRect = rect
        } else {
            // Fallback: anchor to the selection's visible bounding rect so the composer
            // still appears even when the layout manager can't return a precise glyph rect.
            let screenRect = textView.firstRect(forCharacterRange: range, actualRange: nil)
            guard
                let textViewRect = CommentBadgeOverlay.textViewRect(
                    fromScreenRect: screenRect, in: textView
                )
            else { return }
            trailingRect = textViewRect
        }
        onSelectionFinalized?(span, trailingRect, textView)
    }

    // MARK: - Selection

    @MainActor
    func textViewDidChangeSelection(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        guard !isReplacingTextStorage else { return }
        publishSelectionState(in: textView)
    }

    func publishSelectionState(in textView: NSTextView) {
        let range = textView.selectedRange()
        let sourceSpan: Range<Int>? = {
            guard range.length > 0, let doc = lastDoc else { return nil }
            let utf16Range = range.location..<(range.location + range.length)
            return SelectionSourceMapping.sourceSpan(forSelectedUTF16: utf16Range, in: doc)
        }()
        pendingSelectionPublication = (sourceSpan, range.length > 0)
        guard !selectionPublicationScheduled else { return }
        selectionPublicationScheduled = true
        DispatchQueue.main.async {
            self.selectionPublicationScheduled = false
            guard let publication = self.pendingSelectionPublication else { return }
            self.pendingSelectionPublication = nil
            self.selectedSourceSpan = publication.sourceSpan
            guard publication.hasSelection != self.lastPublishedSelectionState else { return }
            self.lastPublishedSelectionState = publication.hasSelection
            self.onSelectionChanged?(publication.hasSelection)
        }
    }

    // MARK: - Link clicks

    /// Routes a clicked link through `MarkdownLinkRouting`.
    ///
    /// `.document(url)` — opens via `onOpenDocumentLink` so the new tab inherits
    /// this document's terminal association (INT-748 PR2); falls back to the
    /// static `GhosttyRuntime.openDocumentHandler` path when unset.
    ///
    /// `.external(url)` — routes through `GhosttyRuntime.openURL`, which runs the
    /// full `URLClassifier` + block-confirm modal pipeline.
    ///
    /// Returning `true` suppresses NSTextView's default `NSWorkspace.open`.
    @MainActor
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else {
            return true
        }
        switch MarkdownLinkRouting.route(url) {
        case .document(let docURL):
            if let onOpenDocumentLink {
                onOpenDocumentLink(docURL)
            } else {
                GhosttyRuntime.openURL(docURL)
            }
        case .external(let extURL):
            GhosttyRuntime.openURL(extURL)
        }
        return true
    }

    // MARK: - Scroll anchor

    /// Reads the UTF-8 source offset of the top visible glyph in the scroll view.
    func scrollAnchorSourceOffset() -> Int? {
        guard let textView,
            let scrollView = textView.enclosingScrollView,
            let attr = currentAttr,
            attr.length > 0
        else { return nil }

        let clipBounds = scrollView.contentView.bounds
        let topY = clipBounds.minY
        guard topY > 1 else { return nil }

        guard let layoutManager = textView.textLayoutManager,
            let contentStorage = textView.textContentStorage
        else { return nil }

        let inset = textView.textContainerInset
        let topInContainer = topY - inset.height

        var foundUTF16: Int? = nil
        // Start at the visible paragraph even deep into a transcript. A
        // point in paragraph spacing can miss, so keep the full walk as a fallback.
        let first = layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, topInContainer)))
        layoutManager.enumerateTextLayoutFragments(
            from: first?.rangeInElement.location ?? layoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            let fragFrame = fragment.layoutFragmentFrame
            guard fragFrame.maxY > topInContainer else { return true }
            for lineFragment in fragment.textLineFragments {
                let lineFrame = lineFragment.typographicBounds.offsetBy(
                    dx: fragFrame.origin.x, dy: fragFrame.origin.y
                )
                guard lineFrame.maxY > topInContainer else { continue }
                let localPoint = NSPoint(x: 0, y: max(0, topInContainer - fragFrame.origin.y))
                let lineIdx = lineFragment.characterIndex(for: localPoint)
                let absOffset = contentStorage.offset(
                    from: contentStorage.documentRange.location,
                    to: fragment.rangeInElement.location
                )
                foundUTF16 = absOffset + lineIdx
                return false
            }
            return false
        }

        guard let utf16Idx = foundUTF16, utf16Idx < attr.length,
            let doc = lastDoc
        else { return nil }
        // INT-567: intra-run precise mapping instead of the old run-start-only
        // .sourceOffset attribute — a glyph halfway through a long paragraph
        // anchors to its own byte offset, not the paragraph start.
        return SelectionSourceMapping.sourceOffset(forRenderedUTF16: utf16Idx, in: doc)
    }

    /// Scrolls the text view so the line containing `sourceOffset` is at the top.
    @discardableResult
    func scrollToSourceOffset(_ targetOffset: Int) -> Bool {
        guard let textView,
            let attr = currentAttr,
            attr.length > 0,
            let doc = lastDoc
        else { return false }

        let mapped: Int
        if targetOffset == 0 {
            mapped = 0
        } else {
            guard
                let sourceMapped = SelectionSourceMapping.renderedUTF16Offset(
                    forSourceOffset: targetOffset, in: doc
                )
            else { return false }
            mapped = sourceMapped
        }
        // The preceding-run fallback can return the rendered end of the last run
        // (== attr.length); clamp so the location/fragment lookup below stays valid.
        let idx = min(mapped, attr.length - 1)

        guard let layoutManager = textView.textLayoutManager,
            let contentStorage = textView.textContentStorage
        else { return false }

        guard
            let location = contentStorage.location(
                contentStorage.documentRange.location,
                offsetBy: idx
            )
        else { return false }

        // INT-567: a TextKit 2 layout fragment spans a whole paragraph, so
        // fragment.minY alone would restore to the paragraph start no matter how
        // precise the byte offset is. Descend to the text LINE fragment that
        // contains the mapped index — the mirror of the capture-side line walk
        // in scrollAnchorSourceOffset().
        var targetY: CGFloat? = nil
        layoutManager.enumerateTextLayoutFragments(
            from: location,
            options: [.ensuresLayout]
        ) { fragment in
            let fragFrame = fragment.layoutFragmentFrame
            targetY = fragFrame.minY
            let fragStart = contentStorage.offset(
                from: contentStorage.documentRange.location,
                to: fragment.rangeInElement.location
            )
            let localIdx = idx - fragStart
            for lineFragment in fragment.textLineFragments
            where NSLocationInRange(localIdx, lineFragment.characterRange) {
                targetY = fragFrame.origin.y + lineFragment.typographicBounds.minY
                break
            }
            return false
        }

        guard let y = targetY else { return false }

        let inset = textView.textContainerInset
        let scrollY = max(0, y + inset.height - 4)
        // Preserve the horizontal position: the source anchor is a vertical
        // concept, and since INT-687 wide tables give the document a real
        // horizontal range — snapping x to 0 on every reload would yank a
        // user off the column they were inspecting. The clip view clamps the
        // carried-over x if the new content is narrower.
        let currentX = textView.enclosingScrollView?.contentView.bounds.origin.x ?? 0
        textView.scroll(NSPoint(x: currentX, y: scrollY))
        return true
    }

}
