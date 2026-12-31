import AppKit
import AwesoMuxConfig
import AwesoMuxCore

private final class SidebarSubviewOrder {
    let sidebar: NSView
    let detail: NSView
    let position: AppearanceConfig.SidebarPosition

    init(sidebar: NSView, detail: NSView, position: AppearanceConfig.SidebarPosition) {
        self.sidebar = sidebar
        self.detail = detail
        self.position = position
    }

    func compare(_ lhs: NSView, _ rhs: NSView) -> ComparisonResult {
        let lhsRank = rank(of: lhs)
        let rhsRank = rank(of: rhs)
        if lhsRank != rhsRank { return lhsRank < rhsRank ? .orderedAscending : .orderedDescending }
        if lhs === rhs { return .orderedSame }
        let lhsAddress = UInt(bitPattern: Unmanaged.passUnretained(lhs).toOpaque())
        let rhsAddress = UInt(bitPattern: Unmanaged.passUnretained(rhs).toOpaque())
        return lhsAddress < rhsAddress ? .orderedAscending : .orderedDescending
    }

    private func rank(of view: NSView) -> Int {
        let leading = position == .left ? sidebar : detail
        let trailing = position == .left ? detail : sidebar
        if view === leading { return 0 }
        if view === trailing { return 1 }
        return 2
    }
}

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
    private let currentMouseLocation: CurrentMouseLocation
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
    private weak var installedCommandProxy: SidebarSplitProxy?
    private var installedCommandHostGeneration: Int?
    private var didPublishUsableCommandHost = false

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

    // MARK: - Public API

    /// Move the divider so the sidebar pane is `width` points wide, clamped to
    /// `[collapsedWidth, maxSidebarWidth]`. Un-animated.
    func setSidebarWidth(_ width: CGFloat) {
        selectedSidebarWidth = width
        // A deliberate request decides whether the rail is the user's choice: if
        // they're asking for a rail-band width, honor it and don't auto-expand on a
        // later window-widen; otherwise they want an expanded sidebar.
        userChoseRail = width < SidebarWidthPolicy.railThreshold
        // Seed the restore target from the *requested* expanded width, not just
        // rendered ones: a cold launch into a too-narrow window clamps the render
        // straight to the rail, so restore-on-grow would otherwise hand back the
        // policy default instead of the user's persisted width.
        recordIfExpanded(width)
        if isSidebarHidden {
            pendingWidth = width
            return
        }
        guard isViewLoaded, splitView.bounds.width > 0 else {
            pendingWidth = width
            return
        }
        applyPosition(width)
    }

    func setSelectedSidebarWidth(_ width: CGFloat) {
        selectedSidebarWidth = Self.clampedWidth(width, maxWidth: .greatestFiniteMagnitude)
        userChoseRail = selectedSidebarWidth < SidebarWidthPolicy.railThreshold
        recordIfExpanded(selectedSidebarWidth)
        pendingWidth = selectedSidebarWidth
        switch hostMode {
        case .overlay:
            layoutOverlayPreservingAnimation()
            onLiveWidthChange?(selectedSidebarWidth)
        case .persistent:
            setSidebarWidth(selectedSidebarWidth)
        case .hidden:
            break
        }
    }

    @discardableResult
    func setOverlayPresentedImmediately(_ presented: Bool) -> Bool {
        setOverlayPresented(presented, transition: .immediate, reduceMotion: true)
    }

    @discardableResult
    func setOverlayPresented(
        _ presented: Bool,
        transition: SidebarOverlayTransition,
        reduceMotion: Bool
    ) -> Bool {
        guard isSidebarHidden else { return false }
        if presented {
            guard sidebarHostView.layer != nil, overlayAnimator != nil else {
                settleHidden()
                return false
            }
            let wasStablyHidden = hostMode == .hidden
            sidebarHostClipView.isHidden = false
            layoutOverlay(presented: false)
            hostMode = .overlay(width: selectedSidebarWidth)
            installInteractionMonitor()
            hostPresentationState.settle(
                mode: hostMode, effectiveVisibleWidth: selectedSidebarWidth)
            if wasStablyHidden {
                onLiveWidthChange?(sidebarHostClipView.bounds.width)
                overlayAnimator?.cancelAndSettle(
                    presented: false,
                    width: sidebarHostClipView.bounds.width,
                    position: sidebarPosition)
            }
        } else {
            let hasAccessibilityFocus = sidebarAccessibilityFocusIsActive
            guard !hasAccessibilityFocus, interactionMonitor?.isActive != true else {
                interactionMonitor?.synchronizeActiveState()
                return true
            }
            sidebarChild.view.setAccessibilityHidden(true)
        }
        overlayAnimator?.setPresented(
            presented,
            width: sidebarHostClipView.bounds.width,
            position: sidebarPosition,
            transition: transition,
            reduceMotion: reduceMotion
        ) { [weak self] _ in
            self?.finishOverlayTransition(presented: presented)
        }
        return true
    }

    var maxSidebarWidth: CGFloat {
        max(SidebarWidthPolicy.collapsedWidth, paneExtent - terminalMinimumWidth)
    }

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

    func setSidebarHidden(_ hidden: Bool) {
        setPersistentSidebarVisible(!hidden)
    }

    @discardableResult
    func setPersistentSidebarVisible(_ visible: Bool) -> Bool {
        guard !isFinalized else { return false }
        return applyPersistentSidebarVisible(visible) == .applied
    }

    func deliverPersistentSidebarVisible(
        _ visible: Bool
    ) -> SidebarVisibilityDeliveryResult {
        guard !isFinalized else { return .deferredUntilHostReady }
        guard
            isViewLoaded,
            splitView.bounds.width > 0,
            sidebarHostView.layer != nil
        else { return .deferredUntilHostReady }
        return applyPersistentSidebarVisible(visible)
    }

    private func applyPersistentSidebarVisible(
        _ visible: Bool
    ) -> SidebarVisibilityDeliveryResult {
        if visible {
            if !isSidebarHidden, case .persistent = hostMode { return .applied }
            return performAtomicPersistentShow()
        } else {
            if isSidebarHidden, hostMode == .hidden { return .applied }
            return performAtomicPersistentHide()
        }
    }

    func setEdgeTrackingEnabled(_ enabled: Bool) {
        guard enabled != isEdgeTrackingEnabled else { return }
        isEdgeTrackingEnabled = enabled
        guard isViewLoaded else { return }
        edgeTrackingView.isHidden = !enabled
        if enabled {
            installEdgeMouseMovedMonitorIfNeeded()
        } else {
            removeEdgeMouseMovedMonitor()
            edgeTrackingView.invalidatePointer()
        }
    }

    func sidebarPointerChanged(_ inside: Bool) {
        interactionMonitor?.pointerChanged(inside)
    }

    func resampleSidebarPointer() -> Bool? {
        guard isViewLoaded, let window = view.window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: currentMouseLocation())
        edgeTrackingView.synchronizePointer(locationInWindow: windowPoint)
        let sidebarPoint = sidebarChild.view.convert(windowPoint, from: nil)
        return sidebarChild.view.bounds.contains(sidebarPoint)
    }

    func installCommandHandlers(on proxy: SidebarSplitProxy) {
        guard !isFinalized else { return }
        proxy.setSelectedWidth = { [weak self] width in
            self?.setSelectedSidebarWidth(width)
        }
        proxy.setOverlayVisible = { [weak self] visible, transition, reduceMotion in
            self?.setOverlayPresented(
                visible, transition: transition, reduceMotion: reduceMotion) == true
        }
        proxy.setPersistentVisible = { [weak self] visible in
            guard let self else { return .deferredUntilHostReady }
            return self.deliverPersistentSidebarVisible(visible)
        }
        proxy.setPosition = { [weak self] position in
            self?.setSidebarPosition(position)
        }
        proxy.sidebarPointerChanged = { [weak self] inside in
            self?.sidebarPointerChanged(inside)
        }
        proxy.resampleSidebarPointer = { [weak self] in
            self?.resampleSidebarPointer()
        }
        installedCommandProxy = proxy
        installedCommandHostGeneration = proxy.commandHostDidInstall()
        didPublishUsableCommandHost = false
        publishCommandHostUsableIfNeeded()
    }

    private func publishCommandHostUsableIfNeeded() {
        guard
            !isFinalized,
            !didPublishUsableCommandHost,
            let proxy = installedCommandProxy,
            let generation = installedCommandHostGeneration,
            isViewLoaded,
            splitView.bounds.width > 0,
            sidebarHostView.layer != nil
        else { return }
        didPublishUsableCommandHost = true
        proxy.commandHostBecameUsable(for: generation)
    }

    func simulateDividerDragCompletionForTesting() {
        splitView.onDragEnded?()
    }

    var edgeTrackingViewForTesting: SidebarEdgeTrackingView { edgeTrackingView }
    var splitPaneViewsForTesting: [NSView] { splitView.subviews }
    var splitViewForTesting: NSSplitView { splitView }
    var dividerThicknessForTesting: CGFloat { splitView.dividerThickness }
    var sidebarHostViewForTesting: NSView { sidebarHostView }
    var sidebarHostClipViewForTesting: SidebarHostClipView { sidebarHostClipView }
    var hostModeForTesting: SidebarHostMode { hostMode }

    static func dividerCoordinate(
        forSidebarWidth width: CGFloat,
        paneExtent: CGFloat,
        position: AppearanceConfig.SidebarPosition
    ) -> CGFloat {
        let extent = paneExtent.isFinite ? max(0, paneExtent) : 0
        let safeWidth = width.isFinite ? min(max(0, width), extent) : 0
        return position == .left ? safeWidth : extent - safeWidth
    }

    static func sidebarWidth(
        forDividerCoordinate coordinate: CGFloat,
        paneExtent: CGFloat,
        position: AppearanceConfig.SidebarPosition
    ) -> CGFloat {
        let extent = paneExtent.isFinite ? max(0, paneExtent) : 0
        let safeCoordinate = coordinate.isFinite ? min(max(0, coordinate), extent) : 0
        return position == .left ? safeCoordinate : extent - safeCoordinate
    }

    static func clampedWidth(_ proposed: CGFloat, maxWidth: CGFloat) -> CGFloat {
        SidebarWidthPolicy.constrainedLiveWidth(for: proposed, maxWidth: maxWidth)
    }

    /// What a layout-pass reclamp should do. Pure, so the drag-gating policy is
    /// unit-testable without a live `NSSplitView`.
    enum ReclampAction: Equatable {
        case restoreExpanded(CGFloat)
        case clamp(CGFloat)
        case none
    }

    /// Decide the reclamp for one layout pass.
    ///
    /// Restore-on-grow is suppressed during an active divider drag: layout ticks
    /// run inside the drag's nested run loop and `userChoseRail` only flips on
    /// commit, so a sidebar being dragged toward the rail from an expanded start
    /// would satisfy `shouldRestoreExpanded` and get yanked back out — the rail
    /// becomes unreachable by dragging (regression from INT-535 #206).
    ///
    /// The terminal-starvation clamp is NOT suppressed during a drag: a window
    /// shrink concurrent with the drag (display disconnect, Stage Manager) must
    /// still pull the sidebar in so the terminal can't fall below its minimum.
    /// `constrainMaxCoordinate` misses window resizes (see `viewDidLayout`), so the
    /// clamp is the only guard there; it can't fight a real drag because the user
    /// can't drag the divider past `constrainMaxCoordinate` in the first place.
    static func reclampAction(
        currentWidth: CGFloat,
        maxWidth: CGFloat,
        lastExpandedWidth: CGFloat,
        userChoseRail: Bool,
        isDraggingDivider: Bool
    ) -> ReclampAction {
        if !isDraggingDivider,
            SidebarWidthPolicy.shouldRestoreExpanded(
                currentWidth: currentWidth, maxWidth: maxWidth, userChoseRail: userChoseRail
            )
        {
            return .restoreExpanded(lastExpandedWidth)
        }
        let clamped = clampedWidth(currentWidth, maxWidth: maxWidth)
        return clamped == currentWidth ? .none : .clamp(clamped)
    }
}

/// `NSSplitView` whose divider drag we can bracket: `mouseDown` runs AppKit's
/// synchronous divider-tracking loop, so `super.mouseDown` returns only once the
/// drag finishes — the moment to commit the settled width.
final class DividerTrackingSplitView: NSSplitView {
    var onDragEnded: (() -> Void)?
    var sidebarWidthProvider: (() -> CGFloat?)?
    var isPersistentSidebarHidden = false {
        didSet {
            guard isPersistentSidebarHidden != oldValue else { return }
            // Visibility transitions settle the divider explicitly; invalidating layout here
            // first resizes the detail for the thickness change alone.
            window?.invalidateCursorRects(for: self)
        }
    }

    override var dividerThickness: CGFloat {
        isPersistentSidebarHidden ? 0 : super.dividerThickness
    }

    /// True for the duration of a user divider drag's synchronous tracking loop.
    /// Restore-on-grow must not fire inside that loop or it fights the drag and the
    /// rail becomes unreachable from an expanded sidebar (see
    /// `SidebarSplitController.reclampAction`).
    private(set) var isTrackingDividerDrag = false

    override func mouseDown(with event: NSEvent) {
        // Compare the semantic sidebar width supplied by the controller. Only
        // commit if the divider actually moved during the tracking loop — a bare click on the divider
        // (or a cancelled drag) leaves the width unchanged and shouldn't persist.
        let widthBefore = sidebarWidthProvider?()
        isTrackingDividerDrag = true
        // `defer` (not a trailing assignment) so an ObjC exception unwinding through
        // AppKit's nested tracking loop can't weld the flag true and permanently
        // no-op reclamp. It clears AFTER `onDragEnded` commits, so the flag is still
        // set while the commit flips `userChoseRail` — no flag-clear/stale-flag gap.
        defer { isTrackingDividerDrag = false }
        super.mouseDown(with: event)
        if sidebarWidthProvider?() != widthBefore {
            onDragEnded?()
        }
    }
}
