import AppKit
import AwesoMuxConfig
import AwesoMuxCore

private final class SidebarSplitRootView: NSView {
    var onWindowChanged: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?(window)
    }
}

struct SidebarApplicationFocusRecovery {
    let request: SidebarFocusHandoffRequest
    let sidebarAccessibilityElement: Any?
}

/// Native split host for the sidebar/detail divider (INT-535).
///
/// Hosts a bare `NSSplitView` inside a plain `NSViewController`. We deliberately do
/// NOT subclass `NSSplitViewController`: an `NSSplitViewController` returned from an
/// `NSViewControllerRepresentable` inside a SwiftUI window scene silently prevents
/// the window from being created (the scene tears down with no window and no crash).
/// A plain `NSViewController` hosting an `NSSplitView` works and gives us the same
/// real-divider `inLiveResize`. See skill `nssplitviewcontroller-representable-no-window`.
///
/// Because the divider is a real `NSSplitView` divider, dragging it enters genuine
/// AppKit `inLiveResize` — the divider and the libghostty Metal surface share a frame
/// clock (kills the seam shimmer) and the existing `SurfaceResizeUpdatePolicy`
/// coalescing engages for free.
final class SidebarSplitController: NSViewController, NSSplitViewDelegate {
    typealias AddLocalMouseMovedMonitor = (
        NSEvent.EventTypeMask, @escaping (NSEvent) -> NSEvent?
    ) -> Any?
    typealias RemoveLocalMouseMovedMonitor = (Any) -> Void
    typealias CurrentMouseLocation = () -> NSPoint
    typealias ApplicationIsActive = () -> Bool

    /// Fires on every divider resize tick with the sidebar pane's live width.
    var onLiveWidthChange: ((CGFloat) -> Void)?

    /// Fires once when a user divider drag ends.
    var onCommitWidth: ((CGFloat) -> Void)?

    /// Moves focus out of the sidebar before it becomes zero-width and reports
    /// the exact destination plus the focus modalities established there.
    var onSidebarFocusHandoff: ((SidebarFocusHandoffRequest) -> SidebarFocusHandoffOutcome?)?

    var onEdgePointerMove: ((CGFloat, CGFloat) -> Void)?
    var onEdgeExit: (() -> Void)?
    var onTrackingAvailabilityLost: (() -> Void)?
    var hasActiveSidebarAccessibilityFocus: (() -> Bool)?
    var sidebarAccessibilityFocusedElement: (() -> Any?)?
    var onSidebarInteractionChanged: ((Bool) -> Void)?

    /// Minimum width the detail/terminal pane must retain. The sidebar's dynamic
    /// maximum is `splitView.bounds.width - terminalMinimumWidth`, evaluated live so
    /// it self-adjusts as the window resizes. Tunable.
    var terminalMinimumWidth: CGFloat = 480 {
        didSet { guard isViewLoaded else { return }; reclampToBounds() }
    }

    let splitView = DividerTrackingSplitView()
    let edgeTrackingView = SidebarEdgeTrackingView(position: .left)
    let sidebarPaneContainer = NSView()
    let sidebarHostClipView = SidebarHostClipView()
    let sidebarHostView = NSView()
    var overlayAnimator: SidebarOverlayAnimator?
    var interactionMonitor: SidebarInteractionMonitor?
    let sidebarChild: NSViewController
    private let detailChild: NSViewController
    var sidebarViewController: NSViewController { sidebarChild }
    var detailViewController: NSViewController { detailChild }
    var sidebarPosition: AppearanceConfig.SidebarPosition = .left
    var isSidebarHidden = false {
        didSet {
            splitView.isPersistentSidebarHidden = isSidebarHidden
        }
    }
    var isEdgeTrackingEnabled = false
    var hostMode: SidebarHostMode = .persistent(width: SidebarWidthPolicy.expandedWidth)
    var selectedSidebarWidth: CGFloat = SidebarWidthPolicy.expandedWidth
    var hostPresentationState = SidebarHostPresentationState()
    private let overlayAnimationRunner: SidebarOverlayAnimator.AnimationRunner?
    private let overlayPresentationTranslation: (() -> CGFloat?)?
    let interactionFocusedAccessibilityElement: SidebarInteractionMonitor.FocusedAccessibilityElement?
    let interactionNotificationCenter: NotificationCenter
    let interactionAccessibilityRefreshDelay: (() async throws -> Void)?
    let addLocalMouseMovedMonitor: AddLocalMouseMovedMonitor
    let removeLocalMouseMovedMonitor: RemoveLocalMouseMovedMonitor
    let currentMouseLocation: CurrentMouseLocation
    let applicationIsActive: ApplicationIsActive
    /// `NSWorkspace` notifications (e.g. `willSleepNotification`) post through
    /// `NSWorkspace.shared.notificationCenter`, a distinct instance from
    /// `.default` — NOT `interactionNotificationCenter`, which is correct for
    /// the `NSApplication`/`NSWindow` notifications below. Injectable so tests
    /// can post fake sleep notifications without touching the real one.
    let workspaceNotificationCenter: NotificationCenter
    var localMouseMovedMonitor: Any?
    weak var localMouseMovedWindow: NSWindow?
    var windowAcceptedMouseMovesBeforeTracking = false
    var applicationActivityObservations: [NSObjectProtocol] = []
    /// Torn down separately from `applicationActivityObservations` — both
    /// live on `workspaceNotificationCenter`, a different center instance,
    /// and `NotificationCenter.removeObserver` silently no-ops for a token
    /// issued by a different center.
    var workspaceSleepObserver: NSObjectProtocol?
    var workspaceWakeObserver: NSObjectProtocol?
    var acceptsApplicationPointerEvents = true
    /// Single deferred focus-repair record. A hide requested while the primary
    /// window is not key (Settings frontmost, app inactive, or a mid-remount gap)
    /// hides immediately and stashes the handoff here; the two readiness triggers
    /// — primary `didBecomeKey` and Ghostty-surface-readiness — replay the handoff
    /// once the window can accept focus, retry the still-failed modalities per
    /// firing, and clear on success, a persistent show, or detach.
    var pendingFocusRepair: SidebarApplicationFocusRecovery?

    /// Last pane frame `syncSidebarHostFrame` mirrored, for the per-frame early-out.
    /// Invalidated (nil) on any transition that hides the host or changes position so
    /// a re-show always re-mirrors even when the pane frame is unchanged.
    var lastSyncedPaneFrame: CGRect?

    /// Set around our own `setPosition` calls so `splitViewDidResizeSubviews` (which
    /// also fires for programmatic position changes and window layout) does not echo
    /// a programmatic change back out as a "live" width change.
    var isSettingPositionProgrammatically = false
    var isFinalized = false
    weak var installedCommandProxy: SidebarSplitProxy?
    var installedCommandHostGeneration: Int?
    var didPublishUsableCommandHost = false

    /// Width requested before the split had real bounds (first launch / restore).
    /// Applied once the first non-zero layout lands — dodges the zero-bounds trap
    /// where `maxSidebarWidth` collapses to the floor.
    var pendingWidth: CGFloat?

    /// The most recent expanded width the sidebar actually rendered. Restored when
    /// the window grows back after a too-narrow window forced the rail.
    var lastExpandedPaneWidth: CGFloat = SidebarWidthPolicy.expandedWidth

    /// True when the rail is the user's own choice (⌘\ or a drag to the rail), so a
    /// window-widen must NOT auto-expand. Set by every deliberate `setSidebarWidth`.
    var userChoseRail = false

    init(
        sidebar: NSViewController,
        detail: NSViewController,
        overlayPresentationTranslation: (() -> CGFloat?)? = nil,
        overlayAnimationRunner: SidebarOverlayAnimator.AnimationRunner? = nil,
        interactionFocusedAccessibilityElement: SidebarInteractionMonitor.FocusedAccessibilityElement? = nil,
        interactionNotificationCenter: NotificationCenter = .default,
        interactionAccessibilityRefreshDelay: (() async throws -> Void)? = nil,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        addLocalMouseMovedMonitor: @escaping AddLocalMouseMovedMonitor = NSEvent.addLocalMonitorForEvents,
        removeLocalMouseMovedMonitor: @escaping RemoveLocalMouseMovedMonitor = NSEvent.removeMonitor,
        currentMouseLocation: @escaping CurrentMouseLocation = { NSEvent.mouseLocation },
        applicationIsActive: @escaping ApplicationIsActive = { NSApp.isActive }
    ) {
        sidebarChild = sidebar
        detailChild = detail
        self.overlayPresentationTranslation = overlayPresentationTranslation
        self.overlayAnimationRunner = overlayAnimationRunner
        self.interactionFocusedAccessibilityElement = interactionFocusedAccessibilityElement
        self.interactionNotificationCenter = interactionNotificationCenter
        self.interactionAccessibilityRefreshDelay = interactionAccessibilityRefreshDelay
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.addLocalMouseMovedMonitor = addLocalMouseMovedMonitor
        self.removeLocalMouseMovedMonitor = removeLocalMouseMovedMonitor
        self.currentMouseLocation = currentMouseLocation
        self.applicationIsActive = applicationIsActive
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        installSplitPanes()
        edgeTrackingView.isHidden = !isEdgeTrackingEnabled
        edgeTrackingView.position = sidebarPosition
        edgeTrackingView.onPointerMove = { [weak self] pointerX, width in
            self?.onEdgePointerMove?(pointerX, width)
        }
        edgeTrackingView.onExit = { [weak self] in
            self?.onEdgeExit?()
        }
        edgeTrackingView.onAvailabilityLost = { [weak self] in
            guard let self else { return }
            let availabilityLost = self.onTrackingAvailabilityLost
            self.settleDetached()
            availabilityLost?()
        }
        let root = SidebarSplitRootView()
        root.onWindowChanged = { [weak self] window in
            guard let self else { return }
            if window == nil {
                let availabilityLost = self.onTrackingAvailabilityLost
                self.settleDetached()
                availabilityLost?()
            } else {
                self.settleAttached()
            }
        }
        root.addSubview(splitView)
        sidebarHostClipView.wantsLayer = true
        sidebarHostClipView.layer?.masksToBounds = true
        sidebarHostView.wantsLayer = true
        if let layer = sidebarHostView.layer {
            overlayAnimator = SidebarOverlayAnimator(
                layer: layer,
                presentationTranslation: overlayPresentationTranslation,
                animationRunner: overlayAnimationRunner)
        }
        sidebarHostClipView.contentView = sidebarHostView
        sidebarHostClipView.addSubview(sidebarHostView)
        sidebarHostClipView.isHidden = isSidebarHidden
        root.addSubview(sidebarHostClipView)
        root.addSubview(edgeTrackingView)
        view = root
        installApplicationActivityObserversIfNeeded()
    }

    private func installSplitPanes() {
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self
        // A user divider drag runs a synchronous tracking loop inside the split
        // view's mouseDown; commit the settled width when it returns.
        splitView.onDragEnded = { [weak self] in
            guard let self, !self.isSidebarHidden else { return }
            self.onCommitWidth?(self.sidebarPaneWidth)
        }
        splitView.sidebarWidthProvider = { [weak self] in self?.sidebarPaneWidth }
        addChild(sidebarChild)
        addChild(detailChild)
        // NSSplitView treats its direct subviews as panes (index 0 = leading).
        // The sidebar renders from the root-level `sidebarHostView` full-time;
        // `sidebarPaneContainer` is a permanently empty width-reservation spacer
        // that the host mirrors while the sidebar is persistently visible.
        sidebarChild.view.translatesAutoresizingMaskIntoConstraints = true
        sidebarHostView.addSubview(sidebarChild.view)
        sidebarChild.view.frame = sidebarHostView.bounds
        sidebarChild.view.autoresizingMask = [.width, .height]
        if sidebarPosition == .left {
            splitView.addSubview(sidebarPaneContainer)
            splitView.addSubview(detailChild.view)
        } else {
            splitView.addSubview(detailChild.view)
            splitView.addSubview(sidebarPaneContainer)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        splitView.frame = view.bounds
        publishCommandHostUsableIfNeeded()
        if case .overlay = hostMode { layoutOverlayPreservingAnimation(deferringPublication: true) }
        let trackingWidth = max(0, view.bounds.width / 3)
        let trackingFrame = CGRect(
            x: sidebarPosition == .left ? 0 : view.bounds.width - trackingWidth,
            y: 0,
            width: trackingWidth,
            height: view.bounds.height
        )
        if edgeTrackingView.frame != trackingFrame {
            edgeTrackingView.frame = trackingFrame
            edgeTrackingView.republishPointerAfterGeometryChange()
        }
        guard !isSidebarHidden else {
            applyHiddenPosition()
            return
        }
        if let pending = pendingWidth, splitView.bounds.width > 0 {
            pendingWidth = nil
            applyPosition(pending)
        }
        // The sidebar holds its width while the window resizes (shouldAdjustSize
        // returns false for it), so a window shrink alone would let the terminal
        // pane fall below terminalMinimumWidth — AppKit only re-applies
        // constrainMaxCoordinate during a divider drag, not a window resize.
        // Re-clamp on every layout so the terminal can never be starved.
        reclampToBounds()
        syncSidebarHostFrame()
    }

    // Neither override below gates on `view.window == nil` — unlike
    // `root.onWindowChanged`, which only settles on an actual detach. Whether
    // AppKit invokes these during a native fullscreen transition while the
    // sidebar is hover-revealed (and so silently collapses the reveal) is an
    // open question a code trace could not resolve (issue #78): a live
    // `toggleFullScreen()` regression test would be unreliable on the
    // headless macOS CI runners this repo uses (see docs/ci.md), and gating
    // these on window-nil without verifying against the real transition
    // risks breaking whatever other caller currently relies on the
    // unconditional settle. Left open pending a manual smoke test.
    override func viewWillDisappear() {
        let availabilityLost = onTrackingAvailabilityLost
        settleDetached()
        availabilityLost?()
        super.viewWillDisappear()
    }

    override func viewDidDisappear() {
        settleDetached()
        super.viewDidDisappear()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        settleAttached()
    }

    isolated deinit {
        settleFinal()
    }
}

extension SidebarSplitController {
    func setSidebarPosition(_ position: AppearanceConfig.SidebarPosition) {
        guard position != sidebarPosition else { return }
        interactionMonitor?.synchronizeActiveState()
        let preservesVisibleOverlay: Bool
        if isViewLoaded, isSidebarHidden, case .overlay = hostMode,
            interactionMonitor?.isActive == true
        {
            preservesVisibleOverlay = true
        } else {
            preservesVisibleOverlay = false
        }
        if isViewLoaded, isSidebarHidden, case .overlay = hostMode {
            overlayAnimator?.cancelAndSettle(
                presented: preservesVisibleOverlay,
                width: sidebarHostClipView.bounds.width,
                position: sidebarPosition)
            sidebarHostView.layer?.removeAnimation(forKey: SidebarOverlayAnimator.animationKey)
            if !preservesVisibleOverlay {
                settleHidden()
            }
        }
        let width = sidebarPaneWidth
        sidebarPosition = position
        edgeTrackingView.position = position
        guard isViewLoaded else { return }
        reorderPanes(position: position, width: width, preservesVisibleOverlay: preservesVisibleOverlay)
    }

    private func reorderPanes(position: AppearanceConfig.SidebarPosition, width: CGFloat, preservesVisibleOverlay: Bool) {
        view.needsLayout = true
        let responder = view.window?.firstResponder
        let ownsResponder = [sidebarChild.view, detailChild.view].contains { root in
            guard let responderView = responder as? NSView else { return false }
            return responderView === root || responderView.isDescendant(of: root)
        }
        let order = SidebarSubviewOrder(
            sidebar: sidebarPaneContainer, detail: detailChild.view, position: position
        )
        splitView.sortSubviews(
            { lhs, rhs, context in
                guard let context else { return .orderedSame }
                return Unmanaged<SidebarSubviewOrder>.fromOpaque(context)
                    .takeUnretainedValue().compare(lhs, rhs)
            }, context: Unmanaged.passUnretained(order).toOpaque())
        splitView.adjustSubviews()
        if isSidebarHidden {
            applyHiddenPosition()
            if preservesVisibleOverlay {
                layoutOverlay(presented: true)
                overlayAnimator?.cancelAndSettle(
                    presented: true,
                    width: sidebarHostClipView.bounds.width,
                    position: position)
                sidebarHostClipView.isHidden = false
                sidebarChild.view.setAccessibilityHidden(false)
                hostMode = .overlay(width: sidebarHostClipView.bounds.width)
                hostPresentationState.settle(
                    mode: hostMode,
                    effectiveVisibleWidth: sidebarHostClipView.bounds.width)
            }
        } else {
            applyPosition(width)
            // The reserved pane just moved to the other side; mirror it so the host
            // follows the new leading/trailing origin. Drop the cache so the sync
            // runs even if the mirrored frame happens to match.
            lastSyncedPaneFrame = nil
            syncSidebarHostFrame()
        }
        if ownsResponder, view.window?.firstResponder !== responder {
            view.window?.makeFirstResponder(responder)
        }
    }
}
