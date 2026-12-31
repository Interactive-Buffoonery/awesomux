import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

// MARK: - MarkdownTextViewCoordinator

@MainActor
final class MarkdownTextViewCoordinator: NSObject, NSTextViewDelegate {
    @Binding var selectedSourceSpan: Range<Int>?

    /// Cache to avoid rebuilding the attributed string on every SwiftUI pass.
    var lastSource: String?
    var lastDoc: RenderedDocument?
    var lastHighlightColor: NSColor?
    var lastHiddenAnnotationIDs: Set<String> = []
    var lastTextColor: NSColor?
    var lastTerminalBackground: NSColor?
    var lastRelativeLinkBaseURL: URL?
    var lastRemoteDocumentLinkIdentity: ResourceIdentity?
    var lastAllowsDocumentLinks: Bool?
    var currentAttr: NSMutableAttributedString?
    var textStorageRevision = 0
    var adoptedAttributeRevision: Int?

    // Rendered-text view and badge overlay.
    weak var textView: NSTextView?
    weak var badgeOverlay: CommentBadgeOverlay?

    var onSelectionFinalized: ((Range<Int>, NSRect, NSTextView) -> Void)?
    var onSelectionChanged: ((Bool) -> Void)?
    var onSourceUpdateDeferred: (() -> Void)?
    var selectionTouchesMark: Bool = false
    var annotationsInteractive = true

    // Document links inherit the host tab's terminal association.
    var onOpenDocumentLink: ((URL) -> Void)?

    // Branch-changes folding.
    var lastCollapsedSections: Set<String> = []
    var lastSectionIndex: BranchDiffSectionIndex?
    var onSectionToggled: ((String) -> Void)?
    /// Set at click time, consumed by the rebuild the toggle triggers.
    var pendingSectionReanchor: (key: String, offsetFromTop: CGFloat)?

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
    weak var stickyHeader: BranchDiffStickyHeaderView?

    /// Built on the first update pass that carries a section index, not in
    /// `makeNSView`: plain Markdown panes need no header or clipping.
    /// The scroll view retains the header, so the weak reference suffices.
    func installStickyHeaderIfNeeded(in scrollView: NSScrollView) {
        guard stickyHeader == nil else { return }
        // A sibling of the clip view rather than a document subview, so it does
        // not scroll with the text.
        //
        // NSScrollView.isFlipped is unconditionally TRUE on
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
        let scrollX = scrollView.contentView.bounds.origin.x
        textView.scroll(NSPoint(x: scrollX, y: max(0, chrome.rowRect.minY - 4)))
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
        let scrollX = scrollView.contentView.bounds.origin.x
        textView.scroll(NSPoint(x: scrollX, y: max(0, chrome.rowRect.minY - pending.offsetFromTop)))
    }

    init(selectedSourceSpan: Binding<Range<Int>?>) {
        self._selectedSourceSpan = selectedSourceSpan
    }

    // MARK: - Wide-table overflow

    /// Wrap width last applied to prose paragraphs. Nil forces a full pass —
    /// set whenever the text storage is replaced, because a fresh storage's
    /// paragraph styles carry no `tailIndent`.
    var lastProseWrapWidth: CGFloat?
    var geometryPassScheduled = false
    var nextResizeReflowTime: TimeInterval = 0

    var isReplacingTextStorage = false
    var hasPublishedDeferredSourceUpdate = false
    var pendingSelectionPublication: (sourceSpan: Range<Int>?, hasSelection: Bool)?
    var selectionPublicationScheduled = false
    var lastPublishedSelectionState: Bool?

}
