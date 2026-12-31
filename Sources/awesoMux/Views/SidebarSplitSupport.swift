import AppKit
import AwesoMuxCore
import AwesoMuxConfig
import CoreGraphics
import Foundation
import Observation

struct SidebarFocusHandoffRequest: Equatable, Sendable {
    let requiresKeyboardFocus: Bool
    let requiresAccessibilityFocus: Bool
}

@MainActor
struct SidebarFocusHandoffOutcome {
    let destination: NSView
    let keyboardFocusSucceeded: Bool
    let accessibilityFocusSucceeded: Bool

    init(destination: NSView, satisfying request: SidebarFocusHandoffRequest) {
        self.destination = destination
        keyboardFocusSucceeded = request.requiresKeyboardFocus
        accessibilityFocusSucceeded = request.requiresAccessibilityFocus
    }

    init(
        destination: NSView,
        keyboardFocusSucceeded: Bool,
        accessibilityFocusSucceeded: Bool
    ) {
        self.destination = destination
        self.keyboardFocusSucceeded = keyboardFocusSucceeded
        self.accessibilityFocusSucceeded = accessibilityFocusSucceeded
    }
}

enum SidebarHostMode: Equatable {
    case persistent(width: CGFloat)
    case hidden
    case overlay(width: CGFloat)
}

/// The single host's presentation state (INT-845): the mode and visible width
/// the sidebar pane and titlebar read. The titlebar is deliberately STATIC
/// across hover-reveal (#77): it no longer mirrors the overlay slide, so this
/// state carries no translation/animation mirror — the CALayer animation in
/// `SidebarOverlayAnimator` moves only the body. `titlebarReservationWidth` is
/// the whole mode→titlebar mapping.
@Observable
@MainActor
final class SidebarHostPresentationState {
    private(set) var mode: SidebarHostMode
    private(set) var effectiveVisibleWidth: CGFloat
    @ObservationIgnored var onSettleForTesting: (() -> Void)?

    init(mode: SidebarHostMode = .persistent(width: SidebarWidthPolicy.expandedWidth)) {
        self.mode = mode
        switch mode {
        case let .persistent(width), let .overlay(width):
            effectiveVisibleWidth = width
        case .hidden:
            effectiveVisibleWidth = 0
        }
    }

    func settle(mode: SidebarHostMode, effectiveVisibleWidth: CGFloat) {
        // The Observation framework does not dedupe equal writes; `settle` runs per
        // frame during a divider drag, so guard each assignment to avoid spurious
        // observer invalidations of the titlebar and sidebar pane.
        if self.mode != mode { self.mode = mode }
        if self.effectiveVisibleWidth != effectiveVisibleWidth {
            self.effectiveVisibleWidth = effectiveVisibleWidth
        }
        onSettleForTesting?()
    }

    /// The titlebar's sidebar-column reservation for the current mode.
    ///
    /// Persistent mirrors the live column so the brand tracks the divider
    /// frame-for-frame. Hidden and overlay share one constant lockup
    /// reservation, which is what keeps the titlebar static during
    /// hover-reveal (#77): the workspace-title anchor lands at the same
    /// boundary whether the sidebar is away or revealed, so nothing up top
    /// moves while the body slides.
    var titlebarReservationWidth: CGFloat {
        titlebarReservationWidth(leadingInset: AppTitlebarMetrics.trafficLightClearance)
    }

    func titlebarReservationWidth(leadingInset: CGFloat) -> CGFloat {
        if case .persistent = mode { return effectiveVisibleWidth }
        return AppTitlebarMetrics.brandWithTextMinimumWidth(leadingInset: leadingInset)
    }
}

enum SidebarPhysicalEdge: Equatable {
    case leading
    case trailing
}

enum SidebarPeekDirection: Equatable {
    case left
    case right
}

enum AppTitlebarLockupAlignment: Equatable {
    case leading
    case trailing
}

struct AppTitlebarLayoutGeometry: Equatable {
    let titlebarWidth: CGFloat
    let sidebarReservationWidth: CGFloat
    let workgroupBoundary: CGFloat
}

struct SidebarPresentationLayoutPolicy {
    let position: AppearanceConfig.SidebarPosition

    var edge: SidebarPhysicalEdge { position == .left ? .leading : .trailing }
    var peekDirection: SidebarPeekDirection { position == .left ? .right : .left }
    var titlebarLockupAlignment: AppTitlebarLockupAlignment {
        position == .left ? .leading : .trailing
    }
    var titlebarLockupOuterPadding: CGFloat { AppTitlebarMetrics.lockupPadding }

    func titlebarGeometry(
        titlebarWidth: CGFloat,
        visibleSidebarWidth: CGFloat,
        trafficLightClearance: CGFloat = AppTitlebarMetrics.trafficLightClearance
    ) -> AppTitlebarLayoutGeometry {
        let width = titlebarWidth.isFinite ? max(0, titlebarWidth) : 0
        let visibleWidth =
            visibleSidebarWidth.isFinite
            ? min(max(0, visibleSidebarWidth), width)
            : 0
        let gutter = min(AppTitlebarMetrics.lockupPadding, width - visibleWidth)
        let boundary: CGFloat
        if position == .left {
            boundary = min(
                width,
                visibleWidth + gutter
                    + max(0, trafficLightClearance + 10 - visibleWidth)
            )
        } else {
            boundary = width - visibleWidth - gutter
        }
        return AppTitlebarLayoutGeometry(
            titlebarWidth: width,
            sidebarReservationWidth: visibleWidth,
            workgroupBoundary: boundary
        )
    }
}

/// Live sidebar width published on every divider tick.
///
/// Scoped deliberately: only the sidebar pane reads `value`, so a drag
/// re-renders just that pane — NOT `ContentView`'s body or the terminal pane
/// (which would re-host per frame). The static titlebar (#77) tracks drags
/// through `SidebarHostPresentationState` instead. The persisted
/// `sidebarWidth` `@State` updates only on commit (drag end), so band-derived
/// layout can switch live during a drag while persistence stays discrete.
@Observable
@MainActor
final class SidebarLiveWidth {
    var value: CGFloat
    init(value: CGFloat) { self.value = value }
}

/// Lets `ContentView` command the native divider position (for the `⌘\` toggle)
/// without holding the `NSSplitViewController` directly. The controller registers
/// its setter in `makeNSViewController`; reading/calling `command` does not create
/// an observation dependency, so invoking it never re-renders `ContentView`.
enum SidebarVisibilityDeliveryResult: Equatable, Sendable {
    case applied
    case deferredUntilHostReady
    case rejected
}

@Observable
@MainActor
final class SidebarSplitProxy {
    private(set) var commandHostGeneration = 0
    private(set) var usableLayoutGeneration = 0

    /// Set by `SidebarSplitView.makeNSViewController`. Moves the divider so the
    /// sidebar pane is the given width (clamped, un-animated).
    @ObservationIgnored var setSelectedWidth: ((CGFloat) -> Void)?
    @ObservationIgnored var setOverlayVisible: ((Bool, SidebarOverlayTransition, Bool) -> Bool)?
    @ObservationIgnored var setPosition: ((AppearanceConfig.SidebarPosition) -> Void)?
    /// Changes only the user's persistent split visibility. Transient hover
    /// presentation must use the overlay host instead of moving this divider.
    @ObservationIgnored var setPersistentVisible: ((Bool) -> SidebarVisibilityDeliveryResult)?
    @ObservationIgnored var sidebarPointerChanged: ((Bool) -> Void)?
    @ObservationIgnored var resampleSidebarPointer: (() -> Bool?)?

    @discardableResult
    func commandHostDidInstall() -> Int {
        commandHostGeneration &+= 1
        return commandHostGeneration
    }

    func commandHostBecameUsable(for generation: Int) {
        guard generation == commandHostGeneration else { return }
        usableLayoutGeneration &+= 1
    }
}
