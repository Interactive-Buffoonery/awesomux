import Foundation

public extension TerminalPaneLayout {
    /// Drops runtime-only browser groups while preserving every surviving split.
    func removingBrowserOnlyGroups() -> TerminalPaneLayout? {
        switch self {
        case .pane:
            return self
        case let .documentGroup(group):
            return group.isBrowserOnly ? nil : self
        case let .split(split):
            let first = split.first.removingBrowserOnlyGroups()
            let second = split.second.removingBrowserOnlyGroups()
            switch (first, second) {
            case let (.some(first), .some(second)):
                return .split(split.rebuilding(first: first, second: second))
            case let (.some(layout), nil), let (nil, .some(layout)):
                return layout
            case (nil, nil):
                return nil
            }
        }
    }

    func restoringPane(
        _ pane: TerminalPane,
        beside sibling: PaneMoveOrigin.Sibling,
        parentSplitID: TerminalSplit.ID,
        on edge: PaneMoveEdge,
        fraction: Double,
        preservesFraction: Bool? = nil
    ) -> TerminalPaneLayout? {
        if matchesMoveOriginSibling(sibling) {
            let moved = TerminalPaneLayout.pane(pane)
            return .split(
                TerminalSplit(
                    id: parentSplitID,
                    orientation: edge.orientation,
                    first: edge.placesMovedPaneFirst ? moved : self,
                    second: edge.placesMovedPaneFirst ? self : moved,
                    firstFraction: fraction,
                    preservesFraction: preservesFraction
                ))
        }
        guard case let .split(split) = self else { return nil }
        if let first = split.first.restoringPane(
            pane,
            beside: sibling,
            parentSplitID: parentSplitID,
            on: edge,
            fraction: fraction,
            preservesFraction: preservesFraction
        ) {
            return .split(split.rebuilding(first: first))
        }
        if let second = split.second.restoringPane(
            pane,
            beside: sibling,
            parentSplitID: parentSplitID,
            on: edge,
            fraction: fraction,
            preservesFraction: preservesFraction
        ) {
            return .split(split.rebuilding(second: second))
        }
        return nil
    }

    private func matchesMoveOriginSibling(_ sibling: PaneMoveOrigin.Sibling) -> Bool {
        switch (self, sibling) {
        case let (.pane(pane), .pane(id)): pane.id == id
        case let (.split(split), .split(id)): split.id == id
        case let (.documentGroup(group), .documentGroup(id)): group.id == id
        case (.pane, .split), (.pane, .documentGroup),
            (.split, .pane), (.split, .documentGroup),
            (.documentGroup, .pane), (.documentGroup, .split):
            false
        }
    }

    func replacingPane(
        id: TerminalPane.ID,
        with replacement: TerminalPaneLayout
    ) -> TerminalPaneLayout? {
        switch self {
        case let .pane(pane):
            return pane.id == id ? replacement : nil

        case let .split(split):
            if let first = split.first.replacingPane(id: id, with: replacement) {
                return .split(split.rebuilding(first: first))
            }

            if let second = split.second.replacingPane(id: id, with: replacement) {
                return .split(split.rebuilding(second: second))
            }

            return nil

        case var .documentGroup(group):
            guard case let .pane(pane) = replacement,
                let index = group.entries.firstIndex(where: { $0.id == id && $0.terminal != nil })
            else { return nil }
            group.replaceEntry(at: index, with: .terminal(pane))
            return .documentGroup(group)
        }
    }

    internal func invalidatingRemoteConnectivityEvidence() -> (layout: TerminalPaneLayout, didChange: Bool) {
        updatingPanes { pane in
            guard
                pane.executionPlan.remoteTarget != nil || pane.remoteFileContext != nil
                    || pane.hasManagedSSHObservation
            else { return false }
            pane.remoteConnectivityEpoch = UUID()
            pane.remoteWorkingDirectory = nil
            pane.remoteForegroundLivenessSnapshot = nil
            return true
        }
    }

    internal func markingRemotePanesPossiblyStale() -> (layout: TerminalPaneLayout, didChange: Bool) {
        updatingPanes { pane in
            guard pane.remotePresentationHost != nil,
                pane.remoteConnectionHealth != .possiblyStale
            else { return false }
            pane.remoteConnectionHealth = .possiblyStale
            pane.remoteForegroundLivenessSnapshot = nil
            return true
        }
    }

    private func updatingPanes(
        _ update: (inout TerminalPane) -> Bool
    ) -> (layout: TerminalPaneLayout, didChange: Bool) {
        var changed = false
        let layout = mappingPanes { pane in
            var pane = pane
            if update(&pane) { changed = true }
            return pane
        }
        return (changed ? layout : self, changed)
    }

    /// Replaces the `.documentGroup` leaf with the given `id` without changing
    /// the surrounding split structure. Returns `nil` when the id is not present.
    func replacingDocumentGroup(
        id: DocumentGroup.ID,
        with replacement: DocumentGroup
    ) -> TerminalPaneLayout? {
        replacingDocumentGroup(id: id, with: .documentGroup(replacement))
    }

    func replacingDocumentGroup(
        id: DocumentGroup.ID,
        with replacement: TerminalPaneLayout
    ) -> TerminalPaneLayout? {
        switch self {
        case .pane:
            return nil

        case let .documentGroup(group):
            return group.id == id ? replacement : nil

        case let .split(split):
            if let first = split.first.replacingDocumentGroup(id: id, with: replacement) {
                return .split(split.rebuilding(first: first))
            }

            if let second = split.second.replacingDocumentGroup(id: id, with: replacement) {
                return .split(split.rebuilding(second: second))
            }

            return nil
        }
    }

    /// Removes the `.documentGroup` leaf with the given `id` from the tree.
    /// If the group is one side of a split, the split collapses to its
    /// surviving sibling (mirroring `removingPane`). Returns `nil` when the
    /// id is not found so callers can treat a missing id as a no-op.
    func removingDocumentGroup(id: DocumentGroup.ID) -> TerminalPaneLayout? {
        switch self {
        case .pane:
            return nil  // terminal leaves never match a group id

        case let .split(split):
            if case let .documentGroup(group) = split.first, group.id == id {
                return split.second
            }
            if let first = split.first.removingDocumentGroup(id: id) {
                return .split(split.rebuilding(first: first))
            }

            if case let .documentGroup(group) = split.second, group.id == id {
                return split.first
            }
            if let second = split.second.removingDocumentGroup(id: id) {
                return .split(split.rebuilding(second: second))
            }

            return nil  // id not found anywhere in this split

        case .documentGroup:
            // A group at the layout root: direct matches are handled by the
            // parent split's explicit check before recursion, so reaching here
            // means this leaf didn't match — return nil (not found).
            return nil
        }
    }

    func removingPane(id: TerminalPane.ID) -> TerminalPaneLayout? {
        guard let result = removingPanePreservingDocuments(id: id) else { return nil }
        if result.firstPane != nil { return result.normalizingCompanion() }
        if case .documentGroup = self, result.firstWorkspaceTerminal != nil { return result }

        // The last split-tree terminal is gone. Fill its old slot with an
        // existing terminal tab so its surface keeps the same identity.
        guard var group = result.firstDocumentGroup,
            let index = group.entries.firstIndex(where: { $0.id == group.selectedTabID && $0.terminal?.isBrowser == false })
                ?? group.entries.firstIndex(where: { $0.id != group.companion?.tabID && $0.terminal?.isBrowser == false })
                ?? group.entries.firstIndex(where: { $0.terminal?.isBrowser == false })
        else {
            guard var group = result.firstDocumentGroup,
                let browser = group.entries.first(where: { $0.terminal?.isBrowser == true })
            else { return nil }
            group.companion = nil
            group.selectedTabID = browser.id
            return .documentGroup(group)
        }
        guard let pane = group.entries[index].terminal else { return nil }
        group.removeEntry(at: index)
        if case .documentGroup = self {
            return group.entries.isEmpty
                ? .pane(pane)
                : .split(TerminalSplit(orientation: .vertical, first: .pane(pane), second: .documentGroup(group), firstFraction: 0.6))
        }
        guard let promoted = replacingPane(id: id, with: .pane(pane)) else { return nil }
        return group.entries.isEmpty
            ? promoted.removingDocumentGroup(id: group.id)
            : promoted.replacingDocumentGroup(id: group.id, with: group)?.normalizingCompanion()
    }

    func normalizingCompanion() -> Self {
        guard let original = firstDocumentGroup, let companion = original.companion else { return self }
        var group = original
        group.normalizeCompanion(anchorExists: splitTreePane(id: companion.anchorPaneID) != nil)
        guard group != original else { return self }
        return replacingDocumentGroup(id: group.id, with: group) ?? self
    }

    func selectingTerminalTab(id: TerminalPane.ID) -> TerminalPaneLayout {
        guard var group = firstDocumentGroup, group.selectedTabID != id, group.companion?.tabID != id,
            group.entries.contains(where: { $0.id == id && $0.terminal != nil })
        else { return self }
        group.selectedTabID = id
        return replacingDocumentGroup(id: group.id, with: group) ?? self
    }

    private func removingPanePreservingDocuments(id: TerminalPane.ID) -> TerminalPaneLayout? {
        switch self {
        case let .pane(pane):
            return pane.id == id ? nil : self

        case let .split(split):
            if split.first.contains(paneID: id) {
                if let first = split.first.removingPanePreservingDocuments(id: id) {
                    return .split(split.rebuilding(first: first))
                }

                // The first side vanished with the removed pane; the survivor
                // may be document-only — keep it and let the root guard decide.
                return split.second
            }

            if split.second.contains(paneID: id) {
                if let second = split.second.removingPanePreservingDocuments(id: id) {
                    return .split(split.rebuilding(second: second))
                }

                return split.first
            }

            return self

        case var .documentGroup(group):
            guard let index = group.entries.firstIndex(where: { $0.id == id && $0.terminal != nil })
            else { return self }
            group.removeEntry(at: index)
            return group.entries.isEmpty ? nil : .documentGroup(group)
        }
    }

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
