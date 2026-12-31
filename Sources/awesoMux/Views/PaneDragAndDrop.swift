import AppKit
import AwesoMuxCore
import DesignSystem
import os
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Drag coordinator

/// Pane drag state shared by terminal hosts and the sidebar through the runtime.
/// Source-session checks keep drop overlays within the originating workspace.
@MainActor
@Observable
final class PaneDragCoordinator {
    /// The pane currently being dragged, or nil when no pane drag is in flight.
    /// The dragged pane shows no drop zones on itself; every other pane does.
    private(set) var draggedPaneID: TerminalPane.ID?

    /// Discriminates the live drag so a stale `.onDrop` callback from a previous
    /// gesture can't act on the current one — mirrors the sidebar `dragID` guard.
    private(set) var dragID: UUID?
    private(set) var draggedSessionID: TerminalSession.ID?
    private(set) var generation: UInt64 = 0

    func begin(sessionID: TerminalSession.ID, paneID: TerminalPane.ID) -> UUID {
        generation += 1
        draggedSessionID = sessionID
        let id = UUID()
        draggedPaneID = paneID
        dragID = id
        return id
    }

    func end() {
        draggedSessionID = nil
        draggedPaneID = nil
        dragID = nil
    }

    var isDragging: Bool { draggedPaneID != nil }
}

// MARK: - AppKit drag source

/// AppKit-backed drag source for a pane. Replaces SwiftUI's `.onDrag`, whose
/// only end signal is `DropDelegate.dropExited` — that fires when the in-flight
/// drag merely leaves the origin pane's bounds (killing a real drag mid-gesture),
/// and never fires at all for a drag released over dead space (sidebar, divider,
/// Escape, off-window), leaking `isDragging = true` forever so the full-pane
/// hit-testing overlays eat all terminal mouse input.
///
/// `NSDraggingSource` gives one authoritative `draggingSession(_:endedAt:)`
/// callback that funnels EVERY termination — drop, cancel, Escape, off-window —
/// into `coordinator.end()`. The payload is the same UTF8 JSON `PaneDragItem`
/// under `public.utf8-plain-text`, so the existing SwiftUI `.onDrop` DropDelegates
/// keep working unchanged: SwiftUI drop targets are standard NSView dragging
/// destinations and receive AppKit-originated sessions on the shared dragging
/// pasteboard.
struct PaneDragSource: NSViewRepresentable {
    let sessionID: TerminalSession.ID
    let paneID: TerminalPane.ID
    let coordinator: PaneDragCoordinator
    let glyphName: String
    /// Fired on a stationary double-click (clickCount >= 2) — the title bar uses
    /// this to enter inline rename without the click also starting a drag.
    var onDoubleClick: (() -> Void)?
    /// Fired on a single click that never crossed the drag threshold — the title
    /// bar uses this to focus the pane.
    var onActivate: (() -> Void)?
    /// Builds the right-click menu lazily at click time so disabled-state (e.g.
    /// "Reset" only when user-edited) reflects the live pane.
    var contextMenuItems: (() -> [PaneContextMenuItem])?

    func makeNSView(context: Context) -> DragSourceView {
        let view = DragSourceView()
        view.configure(self)
        return view
    }

    func updateNSView(_ nsView: DragSourceView, context: Context) {
        nsView.configure(self)
    }

    private final class MenuEntry: NSMenuItem {
        var handler: (@MainActor () -> Void)?
    }

    /// The NSView that owns the drag gesture. `mouseDown` records the start; a
    /// drag past the system threshold begins an `NSDraggingSession` whose source
    /// is `self`.
    final class DragSourceView: NSView, NSDraggingSource {
        private var sessionID: TerminalSession.ID?
        private var paneID: TerminalPane.ID?
        private var coordinator: PaneDragCoordinator?
        private var glyphName: String = "dot.square"
        private var mouseDownPoint: NSPoint?
        private var onDoubleClick: (() -> Void)?
        private var onActivate: (() -> Void)?
        private var contextMenuItems: (() -> [PaneContextMenuItem])?

        func configure(_ source: PaneDragSource) {
            sessionID = source.sessionID
            paneID = source.paneID
            coordinator = source.coordinator
            glyphName = source.glyphName
            onDoubleClick = source.onDoubleClick
            onActivate = source.onActivate
            contextMenuItems = source.contextMenuItems
        }

        override func mouseDown(with event: NSEvent) {
            // A double-click is a rename intent, not a drag — clear the drag
            // origin so no later mouseDragged can fire, and forward to the
            // editor. Returning here also means mouseUp sees no mouseDownPoint,
            // so the double-click's first up won't ALSO fire onActivate.
            if event.clickCount >= 2 {
                mouseDownPoint = nil
                onDoubleClick?()
                return
            }
            mouseDownPoint = convert(event.locationInWindow, from: nil)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let mouseDownPoint else { return }
            let current = convert(event.locationInWindow, from: nil)
            let deltaX = current.x - mouseDownPoint.x
            let deltaY = current.y - mouseDownPoint.y
            // 3pt mirrors AppKit's own drag-detection slop; below it the gesture
            // is still a click, not a drag.
            guard (deltaX * deltaX + deltaY * deltaY) >= 9 else { return }
            self.mouseDownPoint = nil
            beginDrag(with: event)
        }

        override func mouseUp(with event: NSEvent) {
            // A single-click press that never crossed the drag threshold is a
            // click → focus the pane. mouseDragged clears mouseDownPoint once a
            // real drag starts, so a completed drag won't fire activate. Gate on
            // clickCount == 1 so the first mouse-up of a double-click (which set
            // mouseDownPoint to nil in mouseDown) doesn't ALSO activate.
            if mouseDownPoint != nil, event.clickCount == 1 {
                onActivate?()
            }
            mouseDownPoint = nil
        }

        // Primary right-click path. AppKit asks the view under the cursor for its
        // menu, so the drag source — which owns the bar's mouse events — must
        // build it rather than relying on a SwiftUI `.contextMenu` that would
        // never see the right-click.
        override func menu(for event: NSEvent) -> NSMenu? {
            guard let items = contextMenuItems?(), !items.isEmpty else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for item in items { menu.addItem(makeMenuItem(item)) }
            return menu
        }

        private func makeMenuItem(_ item: PaneContextMenuItem) -> NSMenuItem {
            let entry = MenuEntry(
                title: item.title,
                action: item.children == nil ? #selector(runMenuItem(_:)) : nil,
                keyEquivalent: ""
            )
            entry.target = item.children == nil ? self : nil
            entry.isEnabled = item.isEnabled
            entry.state = item.isChecked ? .on : .off
            if let swatch = item.swatch {
                entry.image = Self.swatchImage(swatch)
            }
            if let children = item.children {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                for child in children { submenu.addItem(makeMenuItem(child)) }
                entry.submenu = submenu
            } else {
                entry.handler = item.action
            }
            return entry
        }

        private static func swatchImage(_ color: NSColor, diameter: CGFloat = 10) -> NSImage {
            let size = NSSize(width: diameter, height: diameter)
            // NSImage(size:flipped:drawingHandler:) renders into a Retina-aware
            // backing store at the display's actual scale factor, avoiding the
            // blurry 1× bitmap produced by the deprecated lockFocus/unlockFocus path.
            let image = NSImage(size: size, flipped: false) { rect in
                color.setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
            // Template = false so AppKit renders the literal hue, not a tinted mask.
            image.isTemplate = false
            return image
        }

        @objc private func runMenuItem(_ sender: MenuEntry) {
            sender.handler?()
        }

        private func beginDrag(with event: NSEvent) {
            guard let sessionID, let paneID, let coordinator else { return }

            let dragID = coordinator.begin(sessionID: sessionID, paneID: paneID)
            let pasteboardItem = NSPasteboardItem()
            if let data = try? JSONEncoder().encode(
                PaneDragItem(sessionID: sessionID, paneID: paneID, dragID: dragID)
            ) {
                pasteboardItem.setData(data, forType: .init(UTType.utf8PlainText.identifier))
            }

            let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
            let image = Self.dragImage(glyphName: glyphName)
            let imageSize = image.size
            let origin = convert(event.locationInWindow, from: nil)
            draggingItem.setDraggingFrame(
                NSRect(
                    x: origin.x - imageSize.width / 2,
                    y: origin.y - imageSize.height / 2,
                    width: imageSize.width,
                    height: imageSize.height
                ),
                contents: image
            )

            beginDraggingSession(with: [draggingItem], event: event, source: self)
        }

        private static let logger = Logger(
            subsystem: "com.interactivebuffoonery.awesomux",
            category: "pane-drag"
        )

        private static func dragImage(glyphName: String) -> NSImage {
            let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            if let symbol = NSImage(systemSymbolName: glyphName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            {
                return symbol
            }
            logger.debug("SF Symbol \(glyphName, privacy: .public) unavailable; using blank drag image")
            return NSImage(size: NSSize(width: 16, height: 16))
        }

        // The payload never leaves the app — `[]` for `.outsideApplication`
        // preserves the previous `.ownProcess` posture (no cross-app drop).
        func draggingSession(
            _ session: NSDraggingSession,
            sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            switch context {
            case .withinApplication:
                return .move
            case .outsideApplication:
                return []
            @unknown default:
                return []
            }
        }

        func draggingSession(
            _ session: NSDraggingSession,
            willBeginAt screenPoint: NSPoint
        ) {
            // beginDrag already started the session to put its ID on the pasteboard.
        }

        // THE authoritative end signal. Drop, cancel, Escape, off-window — every
        // way a drag can finish funnels here, so the coordinator's active-drag
        // state can never leak. `performDrop` may also call `end()` first; the
        // second `end()` is idempotent.
        func draggingSession(
            _ session: NSDraggingSession,
            endedAt screenPoint: NSPoint,
            operation: NSDragOperation
        ) {
            coordinator?.end()
        }
    }
}

// MARK: - Context menu

/// A single entry for the pane title bar's right-click menu, bridged into an
/// AppKit `NSMenu` because the drag source owns the bar's mouse events (a SwiftUI
/// `.contextMenu` would never see the right-click that the drag source consumes).
struct PaneContextMenuItem {
    let title: String
    let isEnabled: Bool
    var action: @MainActor () -> Void = {}
    /// Non-nil → this item is a submenu parent and `action` is ignored.
    var children: [PaneContextMenuItem]?
    /// A leading color swatch (e.g. a palette dot). Nil → no image.
    var swatch: NSColor?
    /// Renders a checkmark (the current selection in a single-choice submenu).
    var isChecked: Bool = false
}
