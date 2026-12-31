import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Titlebar workspace-name drag region. Captures a stationary double-click for
/// rename while forwarding a press-drag to the window, so the name stays a
/// window-move handle. `WindowDragGesture` is opaque with no documented movement
/// threshold, so an explicit `mouseDown` `clickCount` branch is the reliable
/// contract here rather than SwiftUI gesture arbitration (INT-720).
struct WindowDragRenameHandle: NSViewRepresentable {
    var onDoubleClick: () -> Void

    func makeNSView(context: Context) -> DragRegionView {
        let view = DragRegionView()
        view.onDoubleClick = onDoubleClick
        view.toolTip = Self.tooltip
        return view
    }

    func updateNSView(_ nsView: DragRegionView, context: Context) {
        nsView.onDoubleClick = onDoubleClick
    }

    // The overlay NSView is the hit-test winner, so the tooltip must live on it
    // — a SwiftUI `.help` on the parent cluster is under the overlay and never
    // shows on hover. Same wording as the cluster's `.help` (which stays as the
    // VoiceOver hint).
    static let tooltip = String(
        localized: "Drag to move window · double-click to rename",
        comment: "Tooltip on the titlebar workspace name explaining its pointer affordances."
    )

    final class DragRegionView: NSView {
        var onDoubleClick: (() -> Void)?
        /// The original mouseDown event, held until a drag threshold is crossed.
        /// `performWindowDragWithEvent` is documented to want the *original*
        /// mouseDown event, not a later mouseDragged one.
        private var mouseDownEvent: NSEvent?

        // Match the old `.allowsWindowActivationEvents(true)` layer: a click on
        // an inactive window's name should activate AND start the drag/rename,
        // not just raise the window and swallow the gesture.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount >= 2 {
                mouseDownEvent = nil
                onDoubleClick?()
                return
            }
            // Defer the window drag to mouseDragged (past a threshold) rather
            // than calling performDrag here: performDrag runs a modal
            // event-tracking loop, and entering it on the FIRST click of a
            // double-click can swallow the inter-click timing so the second
            // click never registers as clickCount 2 (rename would be lost).
            // This mirrors PaneDragSource's press-drag disambiguation.
            mouseDownEvent = event
        }

        override func mouseDragged(with event: NSEvent) {
            guard let mouseDownEvent else { return }
            let start = convert(mouseDownEvent.locationInWindow, from: nil)
            let current = convert(event.locationInWindow, from: nil)
            let deltaX = current.x - start.x
            let deltaY = current.y - start.y
            // 3pt mirrors AppKit's own drag slop; below it it's still a click.
            guard (deltaX * deltaX + deltaY * deltaY) >= 9 else { return }
            self.mouseDownEvent = nil
            // Hand the *original* mouseDown event to the Window Server drag —
            // the documented contract for performWindowDragWithEvent.
            window?.performDrag(with: mouseDownEvent)
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownEvent = nil
        }
    }
}
