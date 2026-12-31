import Foundation

public extension TerminalPaneLayout {
    /// Wraps the whole layout in a fresh root split, placing `pane` on the given
    /// edge of it (first slot for `up`/`left`, second for `down`/`right`) at a
    /// 0.5 fraction. The existing tree is reparented untouched — no pane is
    /// recreated. Used to drop a detached pane against a workspace edge.
    func wrappedInRootSplit(
        adding pane: TerminalPane,
        on edge: PaneMoveEdge
    ) -> TerminalPaneLayout {
        let moved = TerminalPaneLayout.pane(pane)
        let split =
            edge.placesMovedPaneFirst
            ? TerminalSplit(orientation: edge.orientation, first: moved, second: self)
            : TerminalSplit(orientation: edge.orientation, first: self, second: moved)
        return .split(split)
    }

    /// Replaces the pane `targetID` with a fresh split that puts `pane` on the
    /// given edge of the target. Returns nil if `targetID` is absent. The target
    /// and moved panes are reparented untouched — neither is recreated.
    func splittingPane(
        id targetID: TerminalPane.ID,
        adding pane: TerminalPane,
        on edge: PaneMoveEdge
    ) -> TerminalPaneLayout? {
        guard let target = splitTreePane(id: targetID) else {
            return nil
        }
        let moved = TerminalPaneLayout.pane(pane)
        let targetLayout = TerminalPaneLayout.pane(target)
        let split =
            edge.placesMovedPaneFirst
            ? TerminalSplit(orientation: edge.orientation, first: moved, second: targetLayout)
            : TerminalSplit(orientation: edge.orientation, first: targetLayout, second: moved)
        return replacingPane(id: targetID, with: .split(split))
    }

    /// Exchanges the positions of two distinct panes in place. Tree shape,
    /// orientations, and fractions are untouched; only the two `TerminalPane`
    /// values swap slots. Returns nil if either id is absent or they are equal.
    func swappingPanes(
        _ firstID: TerminalPane.ID,
        _ secondID: TerminalPane.ID
    ) -> TerminalPaneLayout? {
        guard firstID != secondID,
            let firstPane = splitTreePane(id: firstID),
            let secondPane = splitTreePane(id: secondID)
        else {
            return nil
        }

        return mappingPanes { pane in
            if pane.id == firstID {
                secondPane
            } else if pane.id == secondID {
                firstPane
            } else {
                pane
            }
        }
    }

    func resizingSplit(id: TerminalSplit.ID, firstFraction: Double, manually: Bool = false) -> TerminalPaneLayout {
        switch self {
        case .pane:
            return self

        case let .split(split):
            if split.id == id {
                return .split(manually ? split.manuallyResized(to: firstFraction) : split.rebuilding(firstFraction: firstFraction))
            }

            let first = split.first.resizingSplit(id: id, firstFraction: firstFraction, manually: manually)
            if first != split.first {
                return .split(split.rebuilding(first: first))
            }

            let second = split.second.resizingSplit(id: id, firstFraction: firstFraction, manually: manually)
            if second != split.second {
                return .split(split.rebuilding(second: second))
            }

            return self

        case .documentGroup:
            return self
        }
    }

    func resizingSplit(containing paneID: TerminalPane.ID, by delta: Double) -> TerminalPaneLayout? {
        switch self {
        case .pane:
            return nil

        case let .split(split):
            if let first = split.first.resizingSplit(containing: paneID, by: delta) {
                return .split(split.rebuilding(first: first))
            }

            if let second = split.second.resizingSplit(containing: paneID, by: delta) {
                return .split(split.rebuilding(second: second))
            }

            if split.first.pane(id: paneID) != nil {
                return .split(split.manuallyResized(to: split.firstFraction + delta))
            }

            if split.second.pane(id: paneID) != nil {
                return .split(split.manuallyResized(to: split.firstFraction - delta))
            }

            return nil

        case .documentGroup:
            return nil  // document leaves have no terminal pane ID to resize by
        }
    }

    func mappingPanes(_ transform: (TerminalPane) -> TerminalPane) -> TerminalPaneLayout {
        switch self {
        case let .pane(pane):
            return .pane(transform(pane))

        case let .split(split):
            return .split(
                split.rebuilding(
                    first: split.first.mappingPanes(transform),
                    second: split.second.mappingPanes(transform)
                )
            )

        case var .documentGroup(group):
            for index in group.entries.indices {
                if let pane = group.entries[index].terminal {
                    group.replaceEntry(at: index, with: .terminal(transform(pane)))
                }
            }
            return .documentGroup(group)
        }
    }
}
