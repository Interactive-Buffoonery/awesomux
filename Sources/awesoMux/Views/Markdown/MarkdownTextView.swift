import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

// MARK: - MarkdownTextView

/// Keep the text storage string equal to `doc.runs.map(\.text).joined()`
/// so `SelectionSourceMapping` can map selections to source offsets.
/// Highlights change only the background color. `CommentBadgeOverlay`
/// draws badges separately so they never add characters to the text.
@MainActor
struct MarkdownTextView: NSViewRepresentable {
    let doc: RenderedDocument

    /// UTF-8 byte offsets, or nil when the selection has no safe source span.
    @Binding var selectedSourceSpan: Range<Int>?

    var highlightColor: NSColor = .systemYellow.withAlphaComponent(0.3)
    /// Adaptive text color derived from the terminal background.
    var textColor: NSColor?
    /// The terminal background itself, for hues that must be tuned against the
    /// surface rather than the app appearance (diff line colors).
    var terminalBackground: NSColor?
    /// Directory used to resolve schemeless relative Markdown links in document panes.
    var relativeLinkBaseURL: URL?
    /// When set, schemeless Markdown destinations resolve against this remote
    /// snapshot identity instead of the local cache directory.
    var remoteDocumentLinkIdentity: ResourceIdentity?
    /// Remote snapshots keep document links actionable for Md→Md navigation;
    /// generated read-only documents still render them as plain text.
    var allowsDocumentLinks = true
    /// Disable actions during a snapshot reload. Keep pills visible so
    /// readers can still locate existing comments.
    var annotationsInteractive = true
    /// When true, copy writes only `.string` so invisible annotation/link
    /// attributes cannot escape through rich pasteboard representations.
    var copiesPlainTextOnly = false

    // Annotation callbacks
    /// Called when a comment pill is clicked. Args: markID, pill rect in overlay coords, overlay view.
    var onPillClicked: ((String, NSRect, NSView) -> Void)?
    /// Called when the add pill is clicked. Args: pill rect in overlay coords, overlay view.
    var onAddPillClicked: ((NSRect, NSView) -> Void)?
    /// When true, suppress the add pill (selection overlaps an existing mark).
    var selectionTouchesMark: Bool = false
    /// Called once with the NSTextView reference so the parent can anchor NSPopovers.
    var onTextViewAvailable: ((NSTextView) -> Void)?
    /// VoiceOver label for the document text. Empty documents override the
    /// generic default so tab-selection handoff still has a named target.
    var textAccessibilityLabel: String = String(
        localized: "Document content",
        comment: "Accessibility label for a document text view with content")

    /// Called when the user finalizes a non-empty text selection that does
    /// not touch an existing mark. Args: source span, trailing
    /// glyph rect in text-view coords, the text view itself (for NSPopover anchoring).
    /// The parent uses this to auto-present the compose popover without a pill-click step.
    var onSelectionFinalized: ((Range<Int>, NSRect, NSTextView) -> Void)?

    /// Reports whether the text view has any selected characters. Unlike
    /// `selectedSourceSpan`, this also covers selections that cross Markdown
    /// blocks and cannot map to one annotation span, but are still valid copy
    /// selections that a live transcript reload must not discard.
    var onSelectionChanged: ((Bool) -> Void)?

    /// Transcript source updates preserve an unchanged selected substring. If
    /// the selected characters changed, the replacement is deferred instead
    /// of destroying the user's selection.
    var protectsSelectionDuringSourceUpdates = false
    var onSourceUpdateDeferred: (() -> Void)?

    var scrollAnchorOffset: Int?

    /// Called from `makeNSView`/`updateNSView` with closures that read and set
    /// the coordinator's source-anchored scroll position.
    var onRegisterScrollAnchorCapture: ((@escaping @MainActor () -> Int?, @escaping @MainActor (Int) -> Bool) -> Void)?

    /// Routes a clicked local-markdown link so the opened tab
    /// inherits this document's terminal association. External links are
    /// unaffected; when nil, document links fall back to `GhosttyRuntime.openURL`.
    var onOpenDocumentLink: ((URL) -> Void)?

    /// Annotation ids whose highlight and pill are suppressed (the pane's
    /// hide-resolved filter).
    var hiddenAnnotationIDs: Set<String> = []

    /// Branch-changes file sections. Nil on every other document kind, which
    /// disables folding and the heading chrome wholesale.
    var sectionIndex: BranchDiffSectionIndex?
    /// Section keys whose body is hidden. Owned by `DocumentTabMemory`.
    var collapsedSections: Set<String> = []
    /// A heading row was clicked (or its VoiceOver button pressed).
    var onSectionToggled: ((String) -> Void)?
    var documentSearch: DocumentSearch?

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
        // Wide tables overflow horizontally instead of wrapping at the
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
        // SelectionAwareTextView reports the committed range after NSTextView's
        // blocking `mouseDown` tracking loop returns; that loop can consume mouseUp.
        let textView = SelectionAwareTextView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 20, height: 20)
        // The container is effectively infinite in BOTH axes. Prose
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
        textView.onSelectionFinished = { [weak coordinator = context.coordinator] selectionView in
            coordinator?.handleSelectionFinished(in: selectionView)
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
        // a clip-view sibling would leave it non-scrolling and in non-flipped
        // space, inverting Y and dropping top-of-document pills at the pane bottom.
        let overlay = CommentBadgeOverlay(frame: textView.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.annotationsInteractive = annotationsInteractive
        context.coordinator.badgeOverlay = overlay
        textView.addSubview(overlay)
        documentSearch?.attach(to: textView, overlay: overlay)

        context.coordinator.textView = textView
        context.coordinator.annotationsInteractive = annotationsInteractive
        textView.copiesPlainTextOnly = copiesPlainTextOnly

        observeScrolling(scrollView, context: context)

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

    private func observeScrolling(_ scrollView: NSScrollView, context: Context) {

        // Observe the wrap basis itself as well as the clip, whose frame can
        // change independently when legacy scrollers appear or disappear.
        for view in [scrollView as NSView, scrollView.contentView] {
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                context.coordinator,
                selector: #selector(MarkdownTextViewCoordinator.clipViewFrameDidChange(_:)),
                name: NSView.frameDidChangeNotification,
                object: view
            )
        }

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
        // surface and vanished. Solid under Increase Contrast.
        let hairlineColor = increaseContrast ? base : base.withAlphaComponent(0.14)


        let update = updateStorage(in: textView, context: context)
        if update.didReplaceTextStorage { documentSearch?.documentChanged() }
        if !update.didDeferSourceUpdate {
            context.coordinator.lastHighlightColor = highlightColor
            context.coordinator.lastHiddenAnnotationIDs = hiddenAnnotationIDs
        }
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

        updateOverlay(in: textView, context: context, update: update, base: base, hairlineColor: hairlineColor)
}
}
