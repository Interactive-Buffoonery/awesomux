import CoreGraphics
import Foundation

enum WindowFrameSettleDecision: Equatable {
    case proceed
    case wait
}

/// Per-view tracking state for the window-frame settle. Value type so the
/// decision stays pure and unit-testable; each surface view owns one and threads
/// it through `decision(...)` on every layout/poll tick. Monotonic
/// `ContinuousClock.Instant` so a boot-time NTP correction can't skew the settle.
///
/// Per-view (not process-global) on purpose: a fresh view on window-reopen or a
/// second window starts with clean state, so the settle can't be "used up" by an
/// earlier window.
struct WindowFrameSettleState: Equatable {
    var lastFrame: CGRect?
    var firstObservedAt: ContinuousClock.Instant?
    var lastChangeAt: ContinuousClock.Instant?

    init() {}
}

/// Waits for the cold-launch window frame to settle before creating a surface.
/// Spawning a shell mid-layout gives one-shot TIOCGWINSZ users such as fastfetch
/// a narrow column count that remains baked into scrollback (INT-548). A pane
/// width can appear stable while the surrounding window is still moving.
/// Watching the frame leaves multi-display restoration to SwiftUI and AppKit.
///
/// Every frame change restarts `settleInterval`; `safetyCapInterval` still
/// permits spawn when a tiling window manager never lets the frame quiesce.
/// This tracks layout rather than animation, so Reduce Motion does not bypass it.
enum WindowFrameSettlePolicy {
    /// How long the window frame must hold unchanged to count as settled. Long
    /// enough to bridge observed early launch frame changes, with margin; short
    /// enough to stay imperceptible at launch.
    static let settleInterval: Duration = .milliseconds(350)

    /// Absolute ceiling on the wait, measured from the first observation. Spawn
    /// anyway once it elapses so a frame that never quiesces can't strand a pane.
    static let safetyCapInterval: Duration = .seconds(2)

    static func decision(
        state: inout WindowFrameSettleState,
        windowFrame: CGRect,
        now: ContinuousClock.Instant
    ) -> WindowFrameSettleDecision {
        if state.firstObservedAt == nil {
            state.firstObservedAt = now
            state.lastChangeAt = now
            state.lastFrame = windowFrame
        }
        if state.lastFrame != windowFrame {
            state.lastFrame = windowFrame
            state.lastChangeAt = now
        }

        let firstObservedAt = state.firstObservedAt ?? now
        if (now - firstObservedAt) >= safetyCapInterval {
            return .proceed
        }

        let lastChangeAt = state.lastChangeAt ?? now
        if (now - lastChangeAt) >= settleInterval {
            return .proceed
        }

        return .wait
    }
}
