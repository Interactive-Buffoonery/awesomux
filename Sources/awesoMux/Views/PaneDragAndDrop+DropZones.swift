import AppKit
import AwesoMuxCore
import DesignSystem
import os
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Drop zone geometry

/// The five drop regions a dragged pane can land on over a target pane. The four
/// edges map to `movePane(adjacentToPane:onEdge:)`; the center maps to
/// `swapPanes`.
enum PaneDropZone: Hashable {
    case edge(PaneMoveEdge)
    case center
}

/// Resolves a point inside a pane's bounds to the drop zone it falls in. The four
/// edge strips occupy a `edgeInset` fraction of each side; the remaining middle is
/// the swap zone. Corners resolve to whichever edge the point is closer to, so
/// every point maps to exactly one zone.
enum PaneDropZoneResolver {
    /// Fraction of the pane's width/height each edge strip occupies.
    static let edgeInset: CGFloat = 0.25

    static func zone(at point: CGPoint, in size: CGSize) -> PaneDropZone {
        guard size.width > 0, size.height > 0 else { return .center }

        let left = size.width * edgeInset
        let right = size.width * (1 - edgeInset)
        let top = size.height * edgeInset
        let bottom = size.height * (1 - edgeInset)

        let inHorizontalEdge = point.x < left || point.x > right
        let inVerticalEdge = point.y < top || point.y > bottom

        // Center: clear of every edge strip.
        if !inHorizontalEdge && !inVerticalEdge {
            return .center
        }

        // Corner overlap: pick the edge whose strip the point penetrates deeper,
        // measured as distance past the strip boundary normalized by pane size so
        // a wide-but-short pane doesn't bias toward the horizontal edges.
        let horizontalDepth: CGFloat =
            point.x < left
            ? (left - point.x) / size.width
            : (point.x > right ? (point.x - right) / size.width : -1)
        let verticalDepth: CGFloat =
            point.y < top
            ? (top - point.y) / size.height
            : (point.y > bottom ? (point.y - bottom) / size.height : -1)

        if horizontalDepth >= verticalDepth {
            return .edge(point.x < left ? .left : .right)
        } else {
            return .edge(point.y < top ? .top : .down)
        }
    }
}

// MARK: - Zone validity

/// The five zone-validity booleans for one (drag, target-pane) pair. Validity is
/// constant for the lifetime of one drag — any layout change kills the drag — so
/// the overlay computes this once and hands the delegate a closure reading it,
/// instead of re-running a full reducer dry-run on every pointer-move event.
/// Cursor and highlight share the cached result.
struct PaneDropZoneValidity {
    var left: Bool
    var right: Bool
    var top: Bool
    var down: Bool
    var center: Bool

    func isValid(_ zone: PaneDropZone) -> Bool {
        switch zone {
        case .edge(.left): left
        case .edge(.right): right
        case .edge(.top): top
        case .edge(.down): down
        case .center: center
        }
    }

    /// Dry-run every zone against the store ONCE. Shared by the delegate (cursor)
    /// and the overlay (highlight) so the two can't drift.
    @MainActor
    static func resolve(
        draggedPaneID: TerminalPane.ID,
        targetPaneID: TerminalPane.ID,
        sessionID: TerminalSession.ID,
        sessionStore: SessionStore
    ) -> PaneDropZoneValidity {
        func canMove(_ edge: PaneMoveEdge) -> Bool {
            sessionStore.canMovePane(
                id: draggedPaneID,
                adjacentToPane: targetPaneID,
                onEdge: edge,
                in: sessionID
            )
        }
        return PaneDropZoneValidity(
            left: canMove(.left),
            right: canMove(.right),
            top: canMove(.top),
            down: canMove(.down),
            center: sessionStore.canSwapPanes(
                firstID: draggedPaneID,
                secondID: targetPaneID,
                in: sessionID
            )
        )
    }
}

// MARK: - Drop delegate

/// Handles a `PaneDragItem` dropped onto a single target pane. Resolves the
/// hovered zone live (driving the highlight) and routes the drop to the store —
/// `movePane(adjacentToPane:onEdge:)` for an edge, `swapPanes` for the center.
/// An invalid zone is surfaced as a disabled highlight while hovering and an
/// `NSSound.beep()` on drop, never a silent no-op.
struct PaneDropDelegate: DropDelegate {
    let targetPaneID: TerminalPane.ID
    let sessionID: TerminalSession.ID
    let sessionStore: SessionStore
    let coordinator: PaneDragCoordinator
    let paneSize: CGSize
    let setHoveredZone: (PaneDropZone?) -> Void
    /// Reads the overlay's cached per-(drag, target) validity. Computed once per
    /// drag; the delegate never re-runs the reducer dry-run itself.
    let isZoneValid: (PaneDropZone) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        coordinator.isDragging
            && coordinator.draggedSessionID == sessionID
            && coordinator.draggedPaneID != targetPaneID
            && info.hasItemsConforming(to: [UTType.utf8PlainText])
    }

    func dropEntered(info: DropInfo) {
        guard validateDrop(info: info) else {
            setHoveredZone(nil)
            return
        }
        setHoveredZone(zone(for: info))
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else {
            setHoveredZone(nil)
            return nil
        }
        let zone = zone(for: info)
        setHoveredZone(zone)
        // Propose `.move` only when the resolved drop would actually be accepted,
        // so the cursor reflects validity; otherwise `.forbidden` (the zone still
        // highlights in its disabled style as the visible-rejection cue on hover).
        return DropProposal(operation: isZoneValid(zone) ? .move : .forbidden)
    }

    func dropExited(info: DropInfo) {
        setHoveredZone(nil)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            setHoveredZone(nil)
            // Clear the active drag immediately on drop; the decode below is
            // async, so the gesture is logically over the moment we accept it.
            // The drag source's `endedAt` hook also calls `end()` — idempotent.
            coordinator.end()
        }
        guard validateDrop(info: info),
            let draggedPaneID = coordinator.draggedPaneID,
            let provider = info.itemProviders(for: [UTType.utf8PlainText]).first
        else {
            return false
        }

        let zone = zone(for: info)
        let expectedDragID = coordinator.dragID
        let targetPaneID = targetPaneID
        let sessionID = sessionID
        let sessionStore = sessionStore

        decodePaneDragItem(from: provider) { item in
            // A decode failure on an accepted drop (`performDrop` already
            // returned true) would be an invisible no-op — surface it.
            guard let item else {
                NSSound.beep()
                return
            }
            // Reject a stale provider from a prior gesture, one whose payload
            // disagrees with the coordinator's live drag, or one that crossed
            // workspaces (the target pane lives in `sessionID`).
            guard item.dragID == expectedDragID,
                item.paneID == draggedPaneID,
                item.sessionID == sessionID
            else {
                NSSound.beep()
                return
            }

            Self.move(item.paneID, to: targetPaneID, zone: zone, in: sessionID, store: sessionStore)
        }
        return true
    }

    @MainActor
    private static func move(
        _ paneID: TerminalPane.ID, to targetPaneID: TerminalPane.ID, zone: PaneDropZone, in sessionID: TerminalSession.ID,
        store sessionStore: SessionStore
    ) {
        let moved: Bool
        let announcement: String
        switch zone {
        case let .edge(edge):
            moved = sessionStore.movePane(
                id: paneID,
                adjacentToPane: targetPaneID,
                onEdge: edge,
                in: sessionID
            )
            announcement = String(
                localized: "Moved pane next to target",
                comment: "VoiceOver announcement after a drag drops a pane onto an edge of another pane."
            )
        case .center:
            moved = sessionStore.swapPanes(
                firstID: paneID,
                secondID: targetPaneID,
                in: sessionID
            )
            announcement = String(
                localized: "Swapped panes",
                comment: "VoiceOver announcement after a drag drops a pane onto the center swap zone of another pane."
            )
        }

        // Invalid / no-op drops are surfaced audibly AND announced rather
        // than swallowed — INT-223 requires invalid drops be visibly
        // rejected, not ignored.
        if moved {
            TerminalAccessibilityAnnouncer.announce(announcement)
        } else {
            NSSound.beep()
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Pane move not allowed",
                    comment: "VoiceOver announcement when a pane drag drops on a zone that can't accept the move."
                )
            )
        }
    }

    private func zone(for info: DropInfo) -> PaneDropZone {
        PaneDropZoneResolver.zone(at: info.location, in: paneSize)
    }
}

// MARK: - Drop zones overlay

/// Overlays a target pane with the five hover-highlighted drop zones while a pane
/// drag is in flight. The dragged pane itself renders no overlay (the caller gates
/// on `coordinator.draggedPaneID != pane.id`).
struct PaneDropZonesOverlay: View {
    let targetPaneID: TerminalPane.ID
    let sessionID: TerminalSession.ID
    let sessionStore: SessionStore
    let coordinator: PaneDragCoordinator
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.awAccent) private var accentResolver
    @Environment(\.terminalBackgroundColor) private var terminalBackground
    @State private var hoveredZone: PaneDropZone?
    /// Cached zone validity for the active drag. Computed lazily once per drag
    /// (validity is constant for a drag's lifetime — any layout change kills it),
    /// keyed off the coordinator's `dragID` so a new gesture recomputes.
    @State private var cachedValidity: PaneDropZoneValidity?
    @State private var cachedDragID: UUID?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let hoveredZone {
                    zoneHighlight(hoveredZone, in: proxy.size)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .onDrop(
                of: [.utf8PlainText],
                delegate: PaneDropDelegate(
                    targetPaneID: targetPaneID,
                    sessionID: sessionID,
                    sessionStore: sessionStore,
                    coordinator: coordinator,
                    paneSize: proxy.size,
                    setHoveredZone: { hoveredZone = $0 },
                    isZoneValid: { isZoneValid($0) }
                )
            )
            .onChange(of: coordinator.isDragging) { _, dragging in
                if !dragging {
                    hoveredZone = nil
                    cachedValidity = nil
                    cachedDragID = nil
                }
            }
        }
        .allowsHitTesting(true)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func zoneHighlight(_ zone: PaneDropZone, in size: CGSize) -> some View {
        let valid = isZoneValid(zone)
        // Both tints route through the contrast picker against the actual
        // terminal background — the zones sit over the terminal surface, whose
        // color is independent of the app chrome (INT-285), so a chrome-keyed
        // accent/red can fall below the WCAG floor. The dashed border (below)
        // carries the valid/invalid distinction; the tint only has to stay
        // legible.
        let tint =
            valid
            ? Color.awesoMux.focusAccent(accentResolver.accent, terminalBackground: terminalBackground)
            : Color.awesoMux.contrastTuned(Color.awesoMux.red, terminalBackground: terminalBackground)
        let frame = zoneFrame(zone, in: size)
        let fillOpacity = reduceTransparency ? 0.30 : 0.20

        RoundedRectangle(cornerRadius: 6)
            .fill(tint.opacity(fillOpacity))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(
                        tint.opacity(valid ? 0.9 : 0.7),
                        style: StrokeStyle(
                            lineWidth: 2,
                            dash: valid ? [] : [5, 4]
                        )
                    )
            }
            .frame(width: frame.width, height: frame.height)
            .position(x: frame.midX, y: frame.midY)
            .animation(nil, value: zone)
    }

    private func zoneFrame(_ zone: PaneDropZone, in size: CGSize) -> CGRect {
        let inset = PaneDropZoneResolver.edgeInset
        let width = size.width
        let height = size.height
        switch zone {
        case .center:
            return CGRect(
                x: width * inset,
                y: height * inset,
                width: width * (1 - 2 * inset),
                height: height * (1 - 2 * inset)
            )
        case .edge(.left):
            return CGRect(x: 0, y: 0, width: width * inset, height: height)
        case .edge(.right):
            return CGRect(x: width * (1 - inset), y: 0, width: width * inset, height: height)
        case .edge(.top):
            return CGRect(x: 0, y: 0, width: width, height: height * inset)
        case .edge(.down):
            return CGRect(x: 0, y: height * (1 - inset), width: width, height: height * inset)
        }
    }

    /// Reads the cached validity for the live drag, computing it once on first
    /// access for this drag (dragID change invalidates). The delegate calls this
    /// through the closure it's handed, so cursor + highlight share one source.
    private func isZoneValid(_ zone: PaneDropZone) -> Bool {
        guard let draggedPaneID = coordinator.draggedPaneID,
            let dragID = coordinator.dragID
        else { return false }

        let validity: PaneDropZoneValidity
        if let cachedValidity, cachedDragID == dragID {
            validity = cachedValidity
        } else {
            validity = PaneDropZoneValidity.resolve(
                draggedPaneID: draggedPaneID,
                targetPaneID: targetPaneID,
                sessionID: sessionID,
                sessionStore: sessionStore
            )
            cachedValidity = validity
            cachedDragID = dragID
        }
        return validity.isValid(zone)
    }
}
