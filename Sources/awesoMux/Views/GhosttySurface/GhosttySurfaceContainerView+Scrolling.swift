import AppKit
import AwesoMuxConfig
import os

extension GhosttySurfaceContainerView {
    func surfaceMetricsDidChange() {
        guard surfaceMetricsSyncTask == nil else {
            return
        }

        surfaceMetricsSyncTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            surfaceMetricsSyncTask = nil
            synchronizeScrollView()
            synchronizeCoreSurface()
        }
    }

    @objc func contentViewBoundsDidChange(_ notification: Notification) {
        guard !isSynchronizingLayout else {
            return
        }

        synchronizeSurfaceView()
    }

    @objc func scrollViewWillStartLiveScroll(_ notification: Notification) {
        isLiveScrolling = true
    }

    @objc func scrollViewDidEndLiveScroll(_ notification: Notification) {
        isLiveScrolling = false
    }

    @objc func scrollViewDidLiveScroll(_ notification: Notification) {
        handleLiveScroll()
    }

    @objc func preferredScrollerStyleDidChange(_ notification: Notification) {
        configureScrollerStyle()
    }

    func configureScrollerStyle() {
        let preferredStyle = NSScroller.preferredScrollerStyle
        scrollView.scrollerStyle = preferredStyle
        updateScrollerVisibility()
    }

    func updateScrollerVisibility() {
        // The browser scrolls its page internally. Keep the outer track only for real scrollback.
        let autoHide = scrollView.scrollerStyle == .overlay || mountedSurfaceView?.pane.isBrowser == true
        guard scrollView.autohidesScrollers != autoHide else { return }
        scrollView.autohidesScrollers = autoHide
        scrollView.tile()
    }

    /// The surface view this container still legitimately owns. After a swap
    /// or collapse another container can adopt `mountedSurfaceView` (which
    /// repoints its `scrollContainer`), but OUR weak reference keeps pointing
    /// at the same runtime-retained view — so a late `layout()` pass or an
    /// already-queued metrics task here must not keep writing geometry into a
    /// view someone else now owns.
    var ownedSurfaceView: GhosttySurfaceNSView? {
        guard let mountedSurfaceView,
            mountedSurfaceView.scrollContainer === self
        else {
            return nil
        }
        return mountedSurfaceView
    }

    #if DEBUG
        var surfaceFrameForTesting: NSRect? {
            ownedSurfaceView?.frame
        }

        var scrollViewportSizeForTesting: CGSize {
            scrollView.contentSize
        }

        func setScrollerStyleForTesting(_ style: NSScroller.Style) {
            scrollView.scrollerStyle = style
            updateScrollerVisibility()
        }
    #endif

    func postFocusReadinessIfMounted(_ surfaceView: GhosttySurfaceNSView) {
        guard mountedSurfaceView === surfaceView,
            surfaceView.scrollContainer === self,
            surfaceView.superview === documentView,
            let contentView = surfaceView.window?.contentView,
            surfaceView.isDescendant(of: contentView)
        else { return }
        GhosttySurfaceFocusReadiness.post(surfaceView)
    }

    func synchronizeLayout() {
        guard !isSynchronizingLayout else {
            return
        }

        isSynchronizingLayout = true
        defer { isSynchronizingLayout = false }

        scrollView.frame = bounds
        // Legacy scroll bars consume part of `bounds`. The AppKit render view
        // and Ghostty's backing size must describe the same visible viewport.
        let viewportSize = scrollView.contentSize
        ownedSurfaceView?.frame.size = viewportSize
        documentView.frame.size.width = viewportSize.width

        synchronizeScrollView()
        synchronizeSurfaceView()
        synchronizeCoreSurface()
    }

    func updateBrowserInset(gridWidth: CGFloat, leftPadding: CGFloat, scale: CGFloat) {
        guard let view = ownedSurfaceView, view.pane.isBrowser else { return }
        // Move only into unused trailing padding. Resizing the surface could drop a column.
        let difference = view.frame.width - gridWidth - 2 * leftPadding
        browserInset = (max(0, difference) * scale / 2).rounded() / scale
        layer?.backgroundColor = browserInset > 0 ? view.runtime.terminalBackgroundColor.cgColor : NSColor.clear.cgColor
        synchronizeSurfaceView()
    }

    private func synchronizeSurfaceView() {
        let visibleRect = scrollView.contentView.documentVisibleRect
        ownedSurfaceView?.frame.origin = NSPoint(x: visibleRect.minX + browserInset, y: visibleRect.minY)
    }

    private func synchronizeCoreSurface() {
        guard let surfaceView = ownedSurfaceView,
            surfaceView.sessionStore.session(id: surfaceView.sessionID)?.layout.visiblePaneIDs.contains(surfaceView.paneID) == true
        else { return }

        let width = scrollView.contentSize.width
        let height = surfaceView.frame.height
        if width > 0, height > 0 {
            surfaceView.mountedSizeDidChange(CGSize(width: width, height: height))
        }
    }

    private func synchronizeScrollView() {
        documentView.frame.size.height = documentHeight()

        if !isLiveScrolling,
            let surfaceView = ownedSurfaceView,
            surfaceView.cellSize.height > 0,
            let scrollbar = surfaceView.scrollbar
        {
            let offsetY =
                CGFloat(scrollbar.rowsBelowVisibleStart)
                * surfaceView.cellSize.height
            scrollView.contentView.scroll(to: CGPoint(x: 0, y: offsetY))
            lastSentScrollRow = scrollbar.visibleStartRow
        }

        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func handleLiveScroll() {
        guard let surfaceView = ownedSurfaceView,
            surfaceView.cellSize.height > 0
        else {
            return
        }

        let visibleRect = scrollView.contentView.documentVisibleRect
        let scrollOffset = documentView.frame.height - visibleRect.origin.y - visibleRect.height
        let requestedRow = max(0, Int(scrollOffset / surfaceView.cellSize.height))
        let row =
            surfaceView.scrollbar.map {
                min(requestedRow, $0.maximumVisibleStartRow)
            } ?? requestedRow
        guard row != lastSentScrollRow else {
            return
        }

        lastSentScrollRow = row
        surfaceView.performBindingAction("scroll_to_row:\(row)")
    }

    private func documentHeight() -> CGFloat {
        let contentHeight = scrollView.contentSize.height
        guard let surfaceView = ownedSurfaceView,
            surfaceView.cellSize.height > 0,
            let scrollbar = surfaceView.scrollbar
        else {
            return contentHeight
        }

        let documentGridHeight = CGFloat(scrollbar.total) * surfaceView.cellSize.height
        let visibleGridHeight = CGFloat(scrollbar.visibleLength) * surfaceView.cellSize.height
        let padding = max(0, contentHeight - visibleGridHeight)
        return max(contentHeight, documentGridHeight + padding)
    }
}
