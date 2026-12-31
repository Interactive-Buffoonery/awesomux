import Foundation

/// The position of a pane within its parent split before a move.
public struct PaneMovePlacement: Hashable, Sendable {
    public let sibling: PaneMoveOrigin.Sibling
    public let parentSplitID: TerminalSplit.ID
    public let edge: PaneMoveEdge
    public let fraction: Double
}

public extension TerminalPaneLayout {
    var firstPane: TerminalPane? {
        switch self {
        case let .pane(pane):
            pane
        case let .split(split):
            split.first.firstPane ?? split.second.firstPane
        case .documentGroup:
            nil
        }
    }

    /// Showing a tab side by side needs a split-tree terminal to anchor it.
    var canToggleCompanion: Bool {
        guard let group = firstDocumentGroup else { return false }
        return group.companion != nil || (firstPane != nil && group.tabToShowSideBySide != nil)
    }

    var firstWorkspaceTerminal: TerminalPane? {
        firstPane ?? firstDocumentGroup?.entries.lazy.compactMap(\.terminal).first(where: \.isBrowser)
    }

    var firstPaneID: TerminalPane.ID {
        guard let id = firstWorkspaceTerminal?.id else {
            preconditionFailure("TerminalPaneLayout must contain at least one pane")
        }

        return id
    }

    var paneIDs: [TerminalPane.ID] {
        var ids: [TerminalPane.ID] = []
        appendPaneIDs(into: &ids)
        return ids
    }

    var visiblePaneIDs: [TerminalPane.ID] {
        var ids: [TerminalPane.ID] = []
        forEachVisiblePane { ids.append($0.id) }
        return ids
    }

    func visiblePaneNumber(for paneID: TerminalPane.ID) -> Int? {
        visiblePaneIDs.firstIndex(of: paneID).map { $0 + 1 }
    }

    var visiblePanes: [TerminalPane] {
        var panes: [TerminalPane] = []
        forEachVisiblePane { panes.append($0) }
        return panes
    }

    var visiblePaneCount: Int {
        var count = 0
        forEachVisiblePane { _ in count += 1 }
        return count
    }

    private func forEachVisiblePane(_ body: (TerminalPane) -> Void) {
        forEachVisiblePane(companion: firstDocumentGroup, body)
    }

    private func forEachVisiblePane(companion group: DocumentGroup?, _ body: (TerminalPane) -> Void) {
        switch self {
        case let .pane(pane):
            body(pane)
            if group?.companion?.anchorPaneID == pane.id, let terminal = group?.companionTab?.terminal {
                body(terminal)
            }
        case let .split(split):
            split.first.forEachVisiblePane(companion: group, body)
            split.second.forEachVisiblePane(companion: group, body)
        case let .documentGroup(group):
            if let pane = group.selectedTerminal { body(pane) }
        }
    }

    var splitTreePaneIDs: [TerminalPane.ID] {
        switch self {
        case let .pane(pane): [pane.id]
        case let .split(split): split.first.splitTreePaneIDs + split.second.splitTreePaneIDs
        case .documentGroup: []
        }
    }

    func splitTreePane(id: TerminalPane.ID) -> TerminalPane? {
        switch self {
        case let .pane(pane): pane.id == id ? pane : nil
        case let .split(split): split.first.splitTreePane(id: id) ?? split.second.splitTreePane(id: id)
        case .documentGroup: nil
        }
    }

    func appendPaneIDs(into ids: inout [TerminalPane.ID]) {
        forEachPane { ids.append($0.id) }
    }

    func appendPanes(into panes: inout [TerminalPane]) {
        forEachPane { panes.append($0) }
    }

    /// Visits every terminal, including hidden tabs, in storage order.
    func forEachPane(_ body: (TerminalPane) -> Void) {
        switch self {
        case let .pane(pane):
            body(pane)
        case let .split(split):
            split.first.forEachPane(body)
            split.second.forEachPane(body)
        case let .documentGroup(group):
            for entry in group.entries {
                if let pane = entry.terminal { body(pane) }
            }
        }
    }

    internal func appendRemotePaneIDs(into ids: inout Set<TerminalPane.ID>) {
        forEachPane { pane in
            if pane.remotePresentationHost != nil { ids.insert(pane.id) }
        }
    }

    func contains(where predicate: (TerminalPane) -> Bool) -> Bool {
        switch self {
        case let .pane(pane):
            predicate(pane)
        case let .split(split):
            split.first.contains(where: predicate)
                || split.second.contains(where: predicate)
        case let .documentGroup(group):
            group.entries.contains { $0.terminal.map(predicate) == true }
        }
    }

    func contains(paneID: TerminalPane.ID) -> Bool {
        pane(id: paneID) != nil
    }

    var paneCount: Int {
        var count = 0
        forEachPane { _ in count += 1 }
        return count
    }

    var isSinglePane: Bool { visiblePaneCount == 1 }

    var hasMultiplePanes: Bool { visiblePaneCount > 1 }

    func split(id: TerminalSplit.ID) -> TerminalSplit? {
        switch self {
        case .pane:
            nil
        case let .split(split):
            if split.id == id {
                split
            } else {
                split.first.split(id: id) ?? split.second.split(id: id)
            }
        case .documentGroup:
            nil
        }
    }

    func pane(id: TerminalPane.ID) -> TerminalPane? {
        switch self {
        case let .pane(pane):
            pane.id == id ? pane : nil
        case let .split(split):
            split.first.pane(id: id) ?? split.second.pane(id: id)
        case let .documentGroup(group):
            group.entries.lazy.compactMap(\.terminal).first { $0.id == id }
        }
    }

    func moveOrigin(of paneID: TerminalPane.ID) -> PaneMovePlacement? {
        guard case let .split(split) = self else { return nil }

        if case let .pane(pane) = split.first, pane.id == paneID {
            return PaneMovePlacement(
                sibling: split.second.moveOriginSibling,
                parentSplitID: split.id,
                edge: split.orientation == .vertical ? .left : .top,
                fraction: split.firstFraction
            )
        }
        if case let .pane(pane) = split.second, pane.id == paneID {
            return PaneMovePlacement(
                sibling: split.first.moveOriginSibling,
                parentSplitID: split.id,
                edge: split.orientation == .vertical ? .right : .down,
                fraction: split.firstFraction
            )
        }
        return split.first.moveOrigin(of: paneID) ?? split.second.moveOrigin(of: paneID)
    }

    private var moveOriginSibling: PaneMoveOrigin.Sibling {
        switch self {
        case let .pane(pane): .pane(pane.id)
        case let .split(split): .split(split.id)
        case let .documentGroup(group): .documentGroup(group.id)
        }
    }

    /// The first `.documentGroup` leaf in tree order. Reducers maintain an
    /// at-most-one-group invariant, so for well-formed layouts this IS the
    /// session's document viewer; for hand-edited multi-group layouts it is the
    /// deterministic pick (first in tree order).
    var firstDocumentGroup: DocumentGroup? {
        switch self {
        case .pane:
            nil
        case let .documentGroup(group):
            group
        case let .split(split):
            split.first.firstDocumentGroup ?? split.second.firstDocumentGroup
        }
    }

    /// Same tree shape, orientations, and pane membership as `other`, ignoring
    /// split UUIDs and `firstFraction`. Move operations mint fresh split IDs and
    /// reset fractions, so raw `==` would never recognize a rearrangement that
    /// reproduces the same visual layout. This is the no-op test that lets a
    /// pointless drag (e.g. the left pane back onto the left workspace edge) be
    /// rejected.
    func isStructurallyEquivalent(to other: TerminalPaneLayout) -> Bool {
        switch (self, other) {
        case let (.pane(lhs), .pane(rhs)):
            return lhs.id == rhs.id
        case let (.split(lhs), .split(rhs)):
            return lhs.orientation == rhs.orientation
                && lhs.first.isStructurallyEquivalent(to: rhs.first)
                && lhs.second.isStructurallyEquivalent(to: rhs.second)
        case let (.documentGroup(lhs), .documentGroup(rhs)):
            return lhs.id == rhs.id
        case (.pane, .split), (.pane, .documentGroup),
            (.split, .pane), (.split, .documentGroup),
            (.documentGroup, .pane), (.documentGroup, .split):
            return false
        }
    }
}
