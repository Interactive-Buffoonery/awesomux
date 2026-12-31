import SwiftUI

/// A single keyed collection keeps each pane's focus identity when a workspace changes rows.
struct MissionControlGrid: Layout {
    let columns: Int
    let width: CGFloat
    let height: CGFloat
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = (subviews.count + columns - 1) / columns
        return CGSize(width: CGFloat(columns) * (width + spacing) - spacing, height: max(0, CGFloat(rows) * (height + spacing) - spacing))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, view) in subviews.enumerated() {
            let offsetX = bounds.minX + CGFloat(index % columns) * (width + spacing)
            let offsetY = bounds.minY + CGFloat(index / columns) * (height + spacing)
            view.place(at: CGPoint(x: offsetX, y: offsetY), anchor: .topLeading, proposal: ProposedViewSize(width: width, height: height))
        }
    }
}

/// Handle the click before native button focus can scroll a clipped tile out from under the pointer.
struct MissionControlPaneClickTarget: NSViewRepresentable {
    let toolTip: String
    let inspect: () -> Void
    let activate: () -> Void

    final class Target: NSView {
        var inspect: (() -> Void)?
        var activate: (() -> Void)?

        @objc func doubleClick(_ gesture: NSClickGestureRecognizer) {
            guard gesture.state == .ended, visibleRect.contains(gesture.location(in: self)) else { return }
            activate?()
        }

        override func mouseDown(with event: NSEvent) {}

        override func mouseUp(with event: NSEvent) {
            guard visibleRect.contains(convert(event.locationInWindow, from: nil)) else { return }
            inspect?()
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    func makeNSView(context: Context) -> Target {
        let view = Target()
        let gesture = NSClickGestureRecognizer(target: view, action: #selector(Target.doubleClick(_:)))
        gesture.numberOfClicksRequired = 2
        gesture.delaysPrimaryMouseButtonEvents = false
        view.addGestureRecognizer(gesture)
        return view
    }
    func updateNSView(_ view: Target, context: Context) {
        view.inspect = inspect
        view.activate = activate
        if view.toolTip != toolTip { view.toolTip = toolTip }
    }
}
