import AppKit
import AwesoMuxConfig
import os

@MainActor
enum GhosttySurfaceFocusReadiness {
    static let didBecomeReadyNotification = Notification.Name(
        "com.interactivebuffoonery.awesomux.ghosttySurfaceFocusDidBecomeReady"
    )

    static func post(
        _ surface: GhosttySurfaceNSView,
        notificationCenter: NotificationCenter = .default
    ) {
        notificationCenter.post(name: didBecomeReadyNotification, object: surface)
    }

    static func surface(from notification: Notification) -> GhosttySurfaceNSView? {
        notification.object as? GhosttySurfaceNSView
    }
}

/// Clears first responder so a surface mounting moments from now can claim
/// focus through its own `requestFocusIfWindowHasNoTarget` path.
///
/// A sidebar control that creates a workspace is still first responder when the
/// new surface mounts, and SwiftUI only reconciles that away ~0.5s later.
/// The mount-time reclaim refuses anything that isn't vacant — by
/// design, or it would steal focus mid-typing — so the new workspace comes up
/// with a dead keyboard until you click into it.
///
/// The surface does not exist yet at creation time. Vacating allows its
/// mount-time reclaim to work; sidebar creation also hands focus over after
/// the view update, since the native outline can retain focus after activation.
///
/// Targets the window rather than `nil`: `makeFirstResponder(nil)` can be
/// refused and the key-view loop can re-land focus inside the sidebar — same
/// reasoning as `SidebarSplitController.redirectStrandedSidebarFocusIfNeeded`.
/// The window is one of the three states the reclaim accepts as vacant.
@MainActor
enum NewWorkspaceFocusHandoff {
    static func vacateFirstResponder(in window: NSWindow? = NSApp.keyWindow) {
        guard let window else { return }
        window.makeFirstResponder(window)
    }
}

@MainActor
final class GhosttySurfaceContainerView: NSView {
    private static let terminalDiagnosticsLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "TerminalDiagnostics"
    )
    private static let terminalDiagnosticsEnabled =
        TerminalDiagnosticsConfiguration.isEnabled()

    let scrollView: NSScrollView
    let documentView: NSView
    weak var mountedSurfaceView: GhosttySurfaceNSView?
    var browserInset: CGFloat = 0
    var isLiveScrolling = false
    var isSynchronizingLayout = false
    var surfaceMetricsSyncTask: Task<Void, Never>?
    var lastSentScrollRow: Int?

    init(contentSize: CGSize) {
        scrollView = NSScrollView()
        documentView = NSView(frame: NSRect(origin: .zero, size: contentSize))

        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setAccessibilityRole(.group)
        setAccessibilityRoleDescription("Terminal pane")
        // The terminal surface owns the accessible output. Keep the wrapper
        // and backing document out of the VoiceOver tree so users don't hear
        // duplicate nested scroll/document landmarks for one terminal pane.
        scrollView.setAccessibilityElement(false)
        documentView.setAccessibilityElement(false)

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.usesPredominantAxisScrolling = true
        configureScrollerStyle()
        scrollView.drawsBackground = false
        scrollView.contentView.clipsToBounds = false
        scrollView.documentView = documentView
        scrollView.contentView.postsBoundsChangedNotifications = true

        addSubview(scrollView)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(contentViewBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewWillStartLiveScroll),
            name: NSScrollView.willStartLiveScrollNotification,
            object: scrollView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewDidEndLiveScroll),
            name: NSScrollView.didEndLiveScrollNotification,
            object: scrollView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewDidLiveScroll),
            name: NSScrollView.didLiveScrollNotification,
            object: scrollView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(preferredScrollerStyleDidChange),
            name: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        surfaceMetricsSyncTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    override var safeAreaInsets: NSEdgeInsets {
        NSEdgeInsetsZero
    }

    func mount(_ surfaceView: GhosttySurfaceNSView, isActive: Bool, contentSize: CGSize) {
        let alignedSize = backingAlignedRect(
            NSRect(origin: .zero, size: contentSize),
            options: .alignAllEdgesNearest
        ).size
        if alignedSize.width > 0,
            alignedSize.height > 0,
            frame.size != alignedSize
        {
            setFrameSize(alignedSize)
        }

        // `alreadyMounted` also requires the surface to still be parented under
        // OUR documentView — self-healing. During a swap/same-shape move two live
        // containers exchange panes in one render pass; container2's mount can
        // adopt the surface container1 just took, and a later container1 pass
        // would otherwise see `mountedSurfaceView === surfaceView`, short-circuit,
        // and leave the surface detached → permanently blank pane.
        let alreadyMounted =
            mountedSurfaceView === surfaceView
            && surfaceView.superview === documentView

        if !alreadyMounted {
            adopt(surfaceView)
        }

        setAccessibilityLabel(surfaceView.accessibilityPaneLabel(isActive: isActive))
        // No `alreadyMounted`/`lastIsActive` gate: the reclaim itself only
        // fires into a vacant responder (nil, the window, or a peer surface),
        // so re-running it on every mount is idempotent — and a collapse can
        // leave the vacancy on a mount where the old edge gate would have
        // skipped it.
        let needsFocus =
            isActive
            && surfaceView.window?.firstResponder !== surfaceView
        if Self.terminalDiagnosticsEnabled {
            // Logged after the mount work so `window_attached` and `responder`
            // describe the state a collapse remount actually lands in
            // (`already_mounted` is the pre-mount decision input).
            let responder = surfaceView.window?.firstResponder
            Self.terminalDiagnosticsLogger.info(
                """
                terminal-diagnostics event=surface-container-mount \
                pane=\(surfaceView.paneID.uuidString.prefix(8), privacy: .public) \
                proposed_points=\(GhosttySurfaceDiagnosticsFormat.sizeDescription(contentSize), privacy: .public) \
                aligned_points=\(GhosttySurfaceDiagnosticsFormat.sizeDescription(alignedSize), privacy: .public) \
                container_bounds=\(GhosttySurfaceDiagnosticsFormat.sizeDescription(self.bounds.size), privacy: .public) \
                already_mounted=\(alreadyMounted, privacy: .public) \
                is_active=\(isActive, privacy: .public) \
                window_attached=\(surfaceView.window != nil, privacy: .public) \
                responder=\(responder.map { String(describing: type(of: $0)) } ?? "nil", privacy: .public) \
                needs_focus=\(needsFocus, privacy: .public)
                """
            )
        }
        if needsFocus {
            surfaceView.requestFocusIfWindowHasNoTarget()
        }
        needsLayout = true
        synchronizeLayout()
        postFocusReadinessIfMounted(surfaceView)
    }

    func unmountSurface() {
        guard let surface = ownedSurfaceView else { return }
        if let window = surface.window, window.firstResponder === surface {
            window.makeFirstResponder(nil)
        }
        surface.scrollContainer = nil
        surface.removeFromSuperview()
        mountedSurfaceView = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, let surfaceView = ownedSurfaceView else { return }
        let sessionID = surfaceView.sessionID
        let paneID = surfaceView.paneID
        // SwiftUI can mount before attaching the container; retry after the
        // outgoing document's controls have left the responder chain.
        DispatchQueue.main.async { [weak self, weak window, weak surfaceView] in
            guard let self, let window, let surfaceView,
                self.window === window, surfaceView.window === window,
                window.isKeyWindow, window.attachedSheet == nil,
                self.ownedSurfaceView === surfaceView,
                surfaceView.superview === self.documentView,
                let contentView = window.contentView,
                surfaceView.isDescendant(of: contentView),
                surfaceView.sessionID == sessionID, surfaceView.paneID == paneID,
                surfaceView.runtime.cachedSurfaceView(for: paneID) === surfaceView,
                PaneFocusCommandHandler.canRequestTerminalFocus(
                    sessionID: sessionID, paneID: paneID, sessionStore: surfaceView.sessionStore)
            else { return }
            surfaceView.requestFocusIfWindowHasNoTarget()
        }
    }

    override func layout() {
        super.layout()
        synchronizeLayout()
    }

    private func adopt(_ surfaceView: GhosttySurfaceNSView) {
        // Only detach the PREVIOUS surface if we still own it. In a swap,
        // container2 adopts the surface this container previously held, then
        // points its `scrollContainer` at container2 — so by the time we run,
        // `previous.scrollContainer !== self`, and detaching it would rip the
        // surface back out of the container that now legitimately owns it.
        if let previous = mountedSurfaceView,
            previous !== surfaceView,
            previous.scrollContainer === self
        {
            previous.scrollContainer = nil
            previous.removeFromSuperview()
        }
        browserInset = 0
        layer?.backgroundColor = NSColor.clear.cgColor
        documentView.clipsToBounds = surfaceView.pane.isBrowser
        mountedSurfaceView = surfaceView
        updateScrollerVisibility()
        surfaceView.scrollContainer = self
        surfaceView.frame = NSRect(origin: .zero, size: scrollView.contentSize)
        surfaceView.autoresizingMask = []
        documentView.addSubview(surfaceView)
        // A container-to-container move within the same window fires no
        // AppKit window callbacks, so the surface's pushed backing state
        // (size, scale, occlusion) can be stale after a split collapse or
        // swap — re-push it here.
        surfaceView.surfaceWasRemounted()
    }
}
