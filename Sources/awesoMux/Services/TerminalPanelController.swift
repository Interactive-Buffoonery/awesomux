import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Observation
import SwiftUI
#if DEBUG
    import os
#endif

@MainActor
@Observable
final class TerminalPanelController {
    var presentation: PopUpTerminalPresentation = .closed

    @ObservationIgnored var store: SessionStore?
    @ObservationIgnored var panel: TerminalPanelWindow?
    @ObservationIgnored var cornerTab: NSPanel?
    @ObservationIgnored weak var parentWindow: NSWindow?
    @ObservationIgnored weak var runtime: GhosttyRuntime?
    @ObservationIgnored weak var mainSessionStore: SessionStore?
    @ObservationIgnored weak var settingsStore: AppSettingsStore?
    @ObservationIgnored var parentObservers: [NSObjectProtocol] = []
    @ObservationIgnored var panelObservers: [NSObjectProtocol] = []
    @ObservationIgnored var pendingFocusWork: DispatchWorkItem?
    @ObservationIgnored let sizeStore: TerminalPanelSizeStore
    @ObservationIgnored var preferredExpandedSize: CGSize
    @ObservationIgnored var liveResizeCapture = PopUpTerminalLiveResizeCapture()
    @ObservationIgnored var bottomInset = AwSpacing.footerChrome
    @ObservationIgnored let focusState = FloatingPanelFocusState()
    @ObservationIgnored var transitionRevision: UInt64 = 0
    @ObservationIgnored var cornerTabUserPositioned = false
    @ObservationIgnored var panelUserPositioned = false
    @ObservationIgnored var isConfirmingClose = false
    @ObservationIgnored let mode: TerminalPanelMode

    #if DEBUG
        // Dedicated smoke-test subsystem, separate from the app's normal
        // logging, so `script/smoke-floating-rebind.sh` can assert the
        // per-workspace rebind fired without filtering on process id or the
        // dev/prod bundle id (INT-799).
        static let smokeRebindLogger = Logger(subsystem: "com.awesomux.smoke", category: "terminal-panel")
    #endif

    // MARK: - Floating-mode state
    //
    // Populated only in floating mode (`slots != nil`); companion leaves these
    // dormant.

    /// Per-workspace slot bookkeeping. `nil` in companion mode (single app-wide
    /// store); non-nil in floating mode. Every floating helper guards on it.
    @ObservationIgnored let slots: FloatingSlotBook?
    @ObservationIgnored var dismissConfirmation = FloatingPanelDismissConfirmationState()
    @ObservationIgnored var pendingDismissConfirmationResetWork: DispatchWorkItem?
    @ObservationIgnored var pendingPromotionTask: Task<Void, Never>?
    @ObservationIgnored var promotionInFlight: InFlightPromotion?
    /// Weak runtime cache for floating dismiss/teardown paths that receive no
    /// runtime parameter.
    @ObservationIgnored weak var lastSeenRuntime: GhosttyRuntime?
    @ObservationIgnored var lastParentWorkspaceTitle: String?
    /// Suppresses re-key announcements while the floating `show` posts its own.
    @ObservationIgnored var isPresentingShow = false

    var promotedSessionID: TerminalSession.ID?
    var promotionPulseSessionID: TerminalSession.ID?
    /// Observable mirror of the slot book's backgrounded-work set, so the
    /// sidebar dot observes one controller. Fed from
    /// `slots.recomputeBackgroundedRunningWork` on every floating mutation path.
    var workspacesWithBackgroundedRunningWork: Set<TerminalSession.ID> = []

    init(mode: TerminalPanelMode = .companion, sizeStore: TerminalPanelSizeStore? = nil) {
        self.mode = mode
        // Companion owns one app-wide store; floating keeps one slot per
        // workspace via the book.
        self.slots = mode.persistsAcrossWorkspaces ? nil : FloatingSlotBook()
        self.sizeStore =
            sizeStore
            ?? TerminalPanelSizeStore(
                key: mode.sizeStoreKey,
                minimumSize: mode.minimumSize
            )
        // Per-display size is resolved when the panel is first built (screen
        // known); seed with the mode default until then.
        preferredExpandedSize = mode.defaultSize
    }

    nonisolated static func expandedOrigin(
        mode: TerminalPanelMode.Anchor,
        size: CGSize,
        reference: CGRect,
        screen: CGRect,
        bottomInset: CGFloat
    ) -> CGPoint {
        switch mode {
        case .bottomTrailing:
            return PopUpTerminalLayout.origin(
                for: size, referenceFrame: reference, screenFrame: screen, bottomInset: bottomInset
            )
        case .center:
            // Floating centers over the parent; fall back to the companion
            // edge origin only if centering can't resolve a frame (never here,
            // reference/screen are non-nil by construction).
            return FloatingPanelLayout.origin(
                panelSize: size, referenceFrame: reference, screenFrame: screen
            )
                ?? PopUpTerminalLayout.origin(
                    for: size, referenceFrame: reference, screenFrame: screen, bottomInset: bottomInset
                )
        }
    }

    /// Clamp a window origin so a window of `size` stays fully on `screen`.
    /// Shared by the user-dragged panel and the user-dragged corner tab so a
    /// display change can't strand either off-screen with no way to recover it.
    nonisolated static func clampedToScreen(origin: CGPoint, size: CGSize, screen: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(origin.x, screen.minX), max(screen.minX, screen.maxX - size.width)),
            y: min(max(origin.y, screen.minY), max(screen.minY, screen.maxY - size.height))
        )
    }

    /// Pure display-change resize decision. A drag to
    /// another monitor sets `panelUserPositioned` *before* `didChangeScreen`
    /// fires, so the reload must NOT gate on it or the destination display's
    /// remembered size never loads. A live resize owns the size and short-
    /// circuits. A user-positioned panel keeps its dragged origin (clamped to
    /// the new screen) at the destination's remembered size; an anchored panel
    /// re-anchors as usual.
    enum DisplayChangeResize: Equatable {
        case skip  // live resize in flight; leave size/frame
        case reanchor(size: CGSize)  // anchored; reanchorWindows applies the size
        case applyFrame(CGRect)  // user-positioned; new size at kept origin
    }

    nonisolated static func displayChangeResize(
        isResizing: Bool,
        userPositioned: Bool,
        storedSize: CGSize?,
        defaultSize: CGSize,
        currentOrigin: CGPoint,
        newScreenVisibleFrame: CGRect
    ) -> DisplayChangeResize {
        guard !isResizing else { return .skip }
        let size = storedSize ?? defaultSize
        guard userPositioned else { return .reanchor(size: size) }
        return .applyFrame(
            CGRect(
                origin: clampedToScreen(origin: currentOrigin, size: size, screen: newScreenVisibleFrame),
                size: size
            ))
    }

    func currentSizeBucket(preferredScreen: NSScreen? = nil) -> String {
        // Floating never sets `parentWindow`, so the panel's own screen is the
        // only live display reference once it exists; `preferredScreen` covers
        // the floating pre-panel load where the parent window is the reference.
        let screenSize =
            preferredScreen?.frame.size
            ?? panel?.screen?.frame.size
            ?? parentWindow?.screen?.frame.size
            ?? NSScreen.main?.frame.size
            ?? CGSize(width: 1920, height: 1080)
        return TerminalPanelSizeStore.bucket(for: screenSize)
    }

    // Floating mode's smart-dismiss; companion never arms it
    // (`mode.interceptsBareEscape == false`).
    func performEscapeDismiss() { dismiss(source: .escape) }

    isolated deinit {
        removeParentObservers()
        removePanelObservers()
    }

    var isVisible: Bool { presentation != .closed }
    var isExpanded: Bool { presentation == .expanded }
    var ownedWindow: NSWindow? { panel }
    /// Observable mirror of the expanded panel's key state, so menu titles can
    /// promise "Minimize" only when the toggle would actually minimize.
    var isPanelFocused: Bool { focusState.isKeyWindow }

    // MARK: - Slot-aggregating members
    //
    // In floating mode these aggregate every slot in the book; in companion mode
    // they read the single `store`. The three whose names collide with the
    // companion base MUST fork — inheriting the companion single-store body on a
    // floating instance would hide live floating surfaces from launch GC.

    var sessionsAtRiskOnQuit: [TerminalSession] {
        if let slots { return slots.allStores.flatMap(\.sessionsAtRiskOnQuit) }
        return store?.sessionsAtRiskOnQuit ?? []
    }

    var retainedPaneIDs: Set<TerminalPane.ID> {
        let stores = slots?.allStores ?? [store].compactMap { $0 }
        return Set(
            stores.flatMap { store in
                store.groups.flatMap { group in
                    group.sessions.flatMap(\.layout.paneIDs)
                }
            })
    }

    /// Standalone entry point: samples via `runtime` internally, unless there
    /// is nothing to apply the sample to (INT-185 — the common F=0 case,
    /// floating panel never opened this session, must not pay for a resample
    /// with no consumer). Callers juggling several `TerminalPanelController`s
    /// at once (the quit path) should sample ONCE themselves and call
    /// `applyTerminalQuitConfirmationSnapshots(_:)` on each instead — see
    /// `AppDelegate.applicationShouldTerminate`.
    func refreshTerminalQuitConfirmationRisks(using runtime: GhosttyRuntime) {
        if let slots {
            let snapshots = slots.allStores.isEmpty ? [] : runtime.currentTerminalQuitConfirmationSnapshots()
            applyTerminalQuitConfirmationSnapshots(snapshots)
            return
        }
        guard let store else { return }
        runtime.refreshTerminalQuitConfirmationRisks(in: store)
    }

    /// INT-185: applies an ALREADY-SAMPLED snapshot list — for a caller
    /// (the quit path) fanning one shared sample out to several controllers
    /// instead of each one resampling the shared surface set independently.
    /// An empty snapshot list is a legitimate input (no floating slot exists
    /// yet); the recompute side effects below still run in that case, same
    /// as before this method existed.
    func applyTerminalQuitConfirmationSnapshots(_ snapshots: [TerminalQuitConfirmationSnapshot]) {
        if let slots {
            for store in slots.allStores {
                store.updateTerminalQuitConfirmationRisks(snapshots)
            }
            // Preserve the dismiss-confirmation auto-reset + recompute the
            // former floating panel controller ran here.
            if dismissConfirmation.isPending,
                let id = slots.activeWorkspaceID,
                let store = slots.store(for: id),
                store.sessionsAtRiskOnClose().isEmpty
            {
                // Close-scoped to match the dismiss gate: a bridged pane away
                // from its prompt is quit-safe but close-risky, so the pending
                // confirmation must survive until the close risk clears too.
                resetDismissConfirmation()
            }
            slots.recomputeBackgroundedRunningWork(isVisible: isVisible)
            workspacesWithBackgroundedRunningWork = slots.workspacesWithBackgroundedRunningWork
            return
        }
        guard let store else { return }
        store.updateTerminalQuitConfirmationRisks(snapshots)
    }

    /// Whether the slot targeted by `toggle()` / `show()` has running work
    /// backgrounded, including the no-workspace sentinel slot. A pure read of
    /// the cached mirror — same passive-TTL freshness the sidebar dot has.
    func hasBackgroundedRunningWork(for workspaceID: TerminalSession.ID?) -> Bool {
        workspacesWithBackgroundedRunningWork.contains(workspaceID ?? FloatingSlotBook.unattachedWorkspaceID)
    }

    func activeFloatingPaneID(for workspaceID: TerminalSession.ID?) -> TerminalPane.ID? {
        slots?.store(for: workspaceID ?? FloatingSlotBook.unattachedWorkspaceID)?.selectedSession?.activePaneID
    }

    /// Close-scoped variant: does the floating slot for
    /// `workspaceID` hold sessions whose close-risk gate would fire?
    func hasRiskyFloatingSessionsOnClose(for workspaceID: TerminalSession.ID) -> Bool {
        guard let store = slots?.store(for: workspaceID) else { return false }
        lastSeenRuntime?.refreshTerminalQuitConfirmationRisks(in: store)
        return !store.sessionsAtRiskOnClose().isEmpty
    }

    /// The daemon identities living in `workspaceID`'s floating slot, if any.
    /// Call BEFORE `evictFloatingSlot` drops the store — a busy floating daemon
    /// is exempt from launch GC while busy, so missing it here orphans it.
    func floatingDaemonIDs(for workspaceID: TerminalSession.ID) -> [TerminalSessionID] {
        guard let store = slots?.store(for: workspaceID) else { return [] }
        var ids: [TerminalSessionID] = []
        for session in store.groups.flatMap(\.sessions) {
            session.layout.forEachPane { ids.append($0.terminalSessionID) }
        }
        return ids
    }

    func updateBottomInset(_ height: CGFloat) {
        guard height.isFinite, height >= 0, abs(bottomInset - height) > 0.25 else {
            return
        }
        bottomInset = height
        reanchorWindows()
    }
}
