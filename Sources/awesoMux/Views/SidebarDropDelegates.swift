import AwesoMuxCore
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

struct SidebarGroupReorderDropDelegate: DropDelegate {
    let groupIDs: [SessionGroup.ID]
    let groupFrames: [SessionGroup.ID: CGRect]
    let isFiltering: Bool
    let activeDragKind: SidebarDragKind?
    let activeDragID: UUID?
    let activeGroupDragSourceID: SessionGroup.ID?
    let setInsertionIndex: (Int?) -> Void
    let onMoveGroup: (SessionGroup.ID, Int) -> Void
    let onDragRefreshed: (SidebarDragKind) -> Void
    let onDropEnded: () -> Void
    let onDropExited: () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        !isFiltering
            && activeDragKind == .group
            && activeDragID != nil
            && info.hasItemsConforming(to: [UTType.utf8PlainText])
    }

    func dropEntered(info: DropInfo) {
        updateInsertionIndex(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard updateInsertionIndex(info: info) else {
            return nil
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        setInsertionIndex(nil)
        onDropExited()
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { onDropEnded() }
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: [UTType.utf8PlainText]).first else {
            return false
        }

        // Hold the drop if the frame cache isn't populated yet rather than
        // letting the resolver bias to the end of the list.
        guard let preRemovalIndex = insertionIndex(for: info.location.y) else {
            return false
        }
        let expectedDragID = activeDragID
        decodeWorkspaceGroupDragItem(from: provider) { item in
            guard item.dragID == expectedDragID else {
                return
            }
            onMoveGroup(item.groupID, preRemovalIndex)
        }
        return true
    }

    @discardableResult
    private func updateInsertionIndex(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else {
            setInsertionIndex(nil)
            return false
        }
        onDragRefreshed(.group)
        // `performDrop` refuses unless the resolver places the drop, so the
        // proposal must be gated on the same condition — otherwise the pointer
        // shows a move cursor and the drop is then silently rejected. Gated on
        // the RAW index: a nil visible index only means "no indicator to draw"
        // for a no-op self-move, which `performDrop` still accepts.
        guard insertionIndex(for: info.location.y) != nil else {
            setInsertionIndex(nil)
            return false
        }
        setInsertionIndex(visibleInsertionIndex(for: info.location.y))
        return true
    }

    private func insertionIndex(for y: CGFloat) -> Int? {
        SidebarInsertionResolver.insertionIndex(
            forDropY: y,
            orderedIDs: groupIDs,
            frames: groupFrames
        )
    }

    private func visibleInsertionIndex(for y: CGFloat) -> Int? {
        guard let candidate = insertionIndex(for: y) else {
            return nil
        }
        return SidebarInsertionResolver.visibleReorderInsertionIndex(
            candidateIndex: candidate,
            sourceID: activeGroupDragSourceID,
            orderedIDs: groupIDs
        )
    }
}

struct SidebarWorkspaceListDropDelegate: DropDelegate {
    let groupID: SessionGroup.ID
    let sessionIDs: [TerminalSession.ID]
    let rowFrames: [TerminalSession.ID: CGRect]
    let currentInsertionIndex: Int?
    let isFiltering: Bool
    let activeDragKind: SidebarDragKind?
    let activeDragID: UUID?
    let activeWorkspaceDragSourceID: TerminalSession.ID?
    let activeWorkspaceDragSourceGroupID: SessionGroup.ID?
    /// Only the pinned section accepts drags from pinned tiles. Moving a
    /// workspace across that boundary requires the pin or unpin command.
    let activeDragSourceIsPinned: Bool
    let allowsCrossGroupMoves: Bool
    let setInsertionIndex: (Int?) -> Void
    let onMoveSession: (TerminalSession.ID, SessionGroup.ID, Int) -> Void
    let onDragRefreshed: (SidebarDragKind) -> Void
    let onDropEnded: () -> Void
    let onDropExited: () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard !activeDragSourceIsPinned else { return false }
        return !isFiltering
            && activeDragKind == .workspace
            && activeDragID != nil
            && (allowsCrossGroupMoves || activeWorkspaceDragSourceGroupID == groupID)
            && info.hasItemsConforming(to: [UTType.utf8PlainText])
    }

    func dropEntered(info: DropInfo) {
        updateInsertionIndex(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard updateInsertionIndex(info: info) else {
            return nil
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        setInsertionIndex(nil)
        onDropExited()
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { onDropEnded() }
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: [UTType.utf8PlainText]).first else {
            return false
        }

        // Hold the drop until row frames are cached rather than biasing to
        // the end of the list.
        guard let preRemovalIndex = insertionIndex(for: info.location.y) else {
            return false
        }
        let dropPoint = info.location
        let capturedSessionIDs = sessionIDs
        let capturedRowFrames = rowFrames
        let expectedDragID = activeDragID
        decodeWorkspaceDragItem(from: provider, expectedDragID: expectedDragID) { item in
            guard item.dragID == expectedDragID else {
                return
            }
            let targetIndex: Int
            if let sourceIndex = capturedSessionIDs.firstIndex(of: item.sessionID),
                SidebarWorkspaceReorderPreview(
                    sourceID: item.sessionID, insertionIndex: currentInsertionIndex,
                    orderedIDs: capturedSessionIDs, frames: capturedRowFrames, spacing: 0
                ) != nil
            {
                targetIndex = SidebarInsertionResolver.postRemovalTargetIndex(
                    sourceIndex: sourceIndex, preRemovalIndex: preRemovalIndex
                )
                guard targetIndex != sourceIndex else { return }
            } else {
                guard
                    let resolved = SidebarInsertionResolver.workspacePostRemovalTargetIndex(
                        sourceID: item.sessionID,
                        dropPoint: dropPoint,
                        preRemovalIndex: preRemovalIndex,
                        orderedIDs: capturedSessionIDs,
                        frames: capturedRowFrames
                    )
                else { return }
                targetIndex = resolved
            }
            var transaction = Transaction()
            transaction.disablesAnimations = capturedSessionIDs.contains(item.sessionID)
            withTransaction(transaction) {
                onMoveSession(item.sessionID, groupID, targetIndex)
            }
        }
        return true
    }

    @discardableResult
    private func updateInsertionIndex(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else {
            setInsertionIndex(nil)
            return false
        }
        onDragRefreshed(.workspace)
        // `performDrop` refuses unless the resolver places the drop, so the
        // proposal must be gated on the same condition — otherwise the pointer
        // shows a move cursor and the drop is then silently rejected. Gated on
        // the RAW index: a nil visible index only means "no indicator to draw"
        // for a no-op self-move, which `performDrop` still accepts.
        guard let candidate = insertionIndex(for: info.location.y) else {
            setInsertionIndex(nil)
            return false
        }
        setInsertionIndex(
            SidebarInsertionResolver.visibleReorderInsertionIndex(
                candidateIndex: candidate,
                sourceID: activeWorkspaceDragSourceID,
                orderedIDs: sessionIDs
            ))
        return true
    }

    private func insertionIndex(for y: CGFloat) -> Int? {
        if activeWorkspaceDragSourceGroupID == groupID,
            let sourceID = activeWorkspaceDragSourceID,
            let index = SidebarWorkspaceReorderPreview.insertionIndex(
                forDropY: y, sourceID: sourceID, currentInsertionIndex: currentInsertionIndex,
                orderedIDs: sessionIDs, frames: rowFrames
            )
        {
            return index
        }
        return SidebarInsertionResolver.insertionIndex(
            forDropY: y,
            orderedIDs: sessionIDs,
            frames: rowFrames
        )
    }

}

struct SidebarWorkspaceHeaderDropDelegate: DropDelegate {
    let groupID: SessionGroup.ID
    let isCollapsed: Bool
    let isFiltering: Bool
    let activeDragKind: SidebarDragKind?
    let activeDragID: UUID?
    /// See `SidebarWorkspaceListDropDelegate.activeDragSourceIsPinned` — a
    /// drag from a pinned tile must not target group chrome.
    let activeDragSourceIsPinned: Bool
    let setIsTargeted: (Bool) -> Void
    let onUncollapse: () -> Void
    let onMoveSession: (TerminalSession.ID, SessionGroup.ID, Int) -> Void
    let onDragRefreshed: (SidebarDragKind) -> Void
    let onDropEnded: () -> Void
    let onDropExited: () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard !activeDragSourceIsPinned else { return false }
        return !isFiltering
            && activeDragKind == .workspace
            && activeDragID != nil
            && info.hasItemsConforming(to: [UTType.utf8PlainText])
    }

    func dropEntered(info: DropInfo) {
        updateTargeted(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard updateTargeted(info: info) else {
            return nil
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        setIsTargeted(false)
        onDropExited()
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { onDropEnded() }
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: [UTType.utf8PlainText]).first else {
            return false
        }

        // The indicator sits just below the header, so the drop belongs
        // at index zero even when the group needs to expand first.
        let expectedDragID = activeDragID
        decodeWorkspaceDragItem(from: provider, expectedDragID: expectedDragID) { item in
            guard item.dragID == expectedDragID else {
                return
            }
            if isCollapsed { onUncollapse() }
            onMoveSession(item.sessionID, groupID, 0)
        }
        return true
    }

    @discardableResult
    private func updateTargeted(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else {
            setIsTargeted(false)
            return false
        }
        onDragRefreshed(.workspace)
        setIsTargeted(true)
        return true
    }
}

struct SidebarEmptyWorkspaceDropDelegate: DropDelegate {
    let isFiltering: Bool
    let activeDragKind: SidebarDragKind?
    let activeDragID: UUID?
    /// See `SidebarWorkspaceListDropDelegate.activeDragSourceIsPinned` — a
    /// drag from a pinned tile must not target an empty group.
    let activeDragSourceIsPinned: Bool
    let setIsTargeted: (Bool) -> Void
    let onAcceptDrop: (TerminalSession.ID) -> Void
    let onDragRefreshed: (SidebarDragKind) -> Void
    let onDropEnded: () -> Void
    let onDropExited: () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard !activeDragSourceIsPinned else { return false }
        return !isFiltering
            && activeDragKind == .workspace
            && activeDragID != nil
            && info.hasItemsConforming(to: [UTType.utf8PlainText])
    }

    func dropEntered(info: DropInfo) {
        updateTargeted(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard updateTargeted(info: info) else {
            return nil
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        setIsTargeted(false)
        onDropExited()
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { onDropEnded() }
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: [UTType.utf8PlainText]).first else {
            return false
        }

        let expectedDragID = activeDragID
        decodeWorkspaceDragItem(from: provider, expectedDragID: expectedDragID) { item in
            guard item.dragID == expectedDragID else {
                return
            }
            onAcceptDrop(item.sessionID)
        }
        return true
    }

    @discardableResult
    private func updateTargeted(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else {
            setIsTargeted(false)
            return false
        }
        onDragRefreshed(.workspace)
        setIsTargeted(true)
        return true
    }
}

/// Reordering must stay within the pinned section. Pinning and unpinning
/// are explicit menu actions.
///
/// Mirrors `SidebarWorkspaceListDropDelegate` exactly: same validateDrop
/// discipline, same held-drop-until-frames-cached guard, same post-removal
/// index conversion. `onMovePinned` takes the FINAL post-removal index
/// (matching `SessionStore.movePinnedSession`'s `moveGroup` convention), so
/// the resolver's `workspacePostRemovalTargetIndex` output feeds it directly.
struct SidebarPinnedReorderDropDelegate: DropDelegate {
    let pinnedSessionIDs: [TerminalSession.ID]
    let rowFrames: [TerminalSession.ID: CGRect]
    let isFiltering: Bool
    let activeDragKind: SidebarDragKind?
    let activeDragID: UUID?
    let activeWorkspaceDragSourceID: TerminalSession.ID?
    let setInsertionIndex: (Int?) -> Void
    let onMovePinned: (Int, Int) -> Void
    let onDragRefreshed: (SidebarDragKind) -> Void
    let onDropEnded: () -> Void
    let onDropExited: () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        // Leads with `!isFiltering`: under a filter the pinned section shows
        // only matching tiles, so visible indices diverge from the backing
        // pinned order — same reason the group delegates reject while
        // filtering.
        guard !isFiltering,
              activeDragKind == .workspace,
              activeDragID != nil,
              let sourceID = activeWorkspaceDragSourceID,
              pinnedSessionIDs.contains(sourceID),
              info.hasItemsConforming(to: [UTType.utf8PlainText]) else {
            return false
        }
        return true
    }

    func dropEntered(info: DropInfo) {
        updateInsertionIndex(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard updateInsertionIndex(info: info) else {
            return nil
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        setInsertionIndex(nil)
        onDropExited()
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { onDropEnded() }
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: [UTType.utf8PlainText]).first else {
            return false
        }

        // Hold the drop until row frames are cached rather than biasing to
        // the end of the list (mirrors the list delegate).
        guard let preRemovalIndex = insertionIndex(for: info.location.y) else {
            return false
        }
        let dropPoint = info.location
        let capturedPinnedIDs = pinnedSessionIDs
        let capturedRowFrames = rowFrames
        let expectedDragID = activeDragID
        decodeWorkspaceDragItem(from: provider, expectedDragID: expectedDragID) { item in
            guard item.dragID == expectedDragID else {
                return
            }
            guard let fromIndex = capturedPinnedIDs.firstIndex(of: item.sessionID) else {
                return
            }
            // Convert the pre-removal insertion point to the final index the
            // element occupies after it's pulled out (nil = dropped on itself).
            guard let targetIndex = SidebarInsertionResolver.workspacePostRemovalTargetIndex(
                sourceID: item.sessionID,
                dropPoint: dropPoint,
                preRemovalIndex: preRemovalIndex,
                orderedIDs: capturedPinnedIDs,
                frames: capturedRowFrames
            ) else {
                return
            }
            onMovePinned(fromIndex, targetIndex)
        }
        return true
    }

    @discardableResult
    private func updateInsertionIndex(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else {
            setInsertionIndex(nil)
            return false
        }
        onDragRefreshed(.workspace)
        // `performDrop` refuses unless the resolver places the drop, so the
        // proposal must be gated on the same condition — otherwise the pointer
        // shows a move cursor and the drop is then silently rejected. Gated on
        // the RAW index: a nil visible index only means "no indicator to draw"
        // for a no-op self-move, which `performDrop` still accepts.
        guard insertionIndex(for: info.location.y) != nil else {
            setInsertionIndex(nil)
            return false
        }
        setInsertionIndex(visibleInsertionIndex(for: info.location.y))
        return true
    }

    private func insertionIndex(for y: CGFloat) -> Int? {
        SidebarInsertionResolver.insertionIndex(
            forDropY: y,
            orderedIDs: pinnedSessionIDs,
            frames: rowFrames
        )
    }

    private func visibleInsertionIndex(for y: CGFloat) -> Int? {
        guard let candidate = insertionIndex(for: y) else {
            return nil
        }
        return SidebarInsertionResolver.visibleReorderInsertionIndex(
            candidateIndex: candidate,
            sourceID: activeWorkspaceDragSourceID,
            orderedIDs: pinnedSessionIDs
        )
    }
}

struct NewWorkspaceInGroupRow: View {
    /// Keep drop-to-create disabled during filtering even if the row stays mounted.
    let isFiltering: Bool
    /// Disambiguates this row from the identical one in every other expanded
    /// group. Without it the VoiceOver rotor lists N items all reading
    /// "New workspace in group", with nothing to tell them apart.
    let groupName: String
    /// False for a populated group: the enclosing `SidebarWorkspaceListDropDelegate`
    /// already resolves anything below the last tile to append, exactly where this
    /// row sits, so a second delegate here would fight it for the same drop.
    /// When false, `isDropTargeted`
    /// can never flip true; the list's insertion line is the only feedback.
    let ownsDropDelegate: Bool
    let activeDragKind: SidebarDragKind?
    let activeDragID: UUID?
    let activeDragSourceIsPinned: Bool
    let verticalPadding: CGFloat
    let onNewSessionInGroup: () -> Void
    let onDragRefreshed: (SidebarDragKind) -> Void
    let onDragEnded: () -> Void
    let onDragExited: () -> Void
    let onAcceptDrop: (TerminalSession.ID) -> Void

    /// WCAG 2.5.8 minimum pointer target. The row IS the target — it is the
    /// whole tap area for creating a workspace, and for an empty group it is
    /// also the sole drop target.
    /// Every child of its `HStack` is shorter than this (a 10pt glyph, a 10pt
    /// mono face), so without an explicit floor compact density lands under the
    /// minimum.
    static let minimumPointerTargetHeight: CGFloat = 24

    /// Names the group so repeated rows are distinguishable in the VoiceOver
    /// rotor — every expanded group renders one of these, and a bare
    /// "New workspace in group" made them identical.
    static func accessibilityLabel(forGroupNamed groupName: String) -> String {
        String(
            localized: "New workspace in \(groupName)",
            comment:
                "VoiceOver label for the row that creates a workspace in a sidebar group, naming the group so repeated rows are distinguishable."
        )
    }

    @State private var isDropTargeted = false

    var body: some View {
        Button {
            onNewSessionInGroup()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 14)

                Text("new workspace")
                    .awFont(AwFont.Mono.pill)

                Spacer(minLength: 4)
            }
            .foregroundStyle(Color.aw.textFaint)
            .padding(.horizontal, 8)
            .padding(.vertical, verticalPadding)
            .frame(
                maxWidth: .infinity,
                minHeight: Self.minimumPointerTargetHeight,
                alignment: .leading
            )
            .background(Color.aw.surface.elevated.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
            // Reserve the dashed border for active drop targets, even in empty groups.
            .overlay {
                if activeDragKind == .workspace, isDropTargeted {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(
                            Color.aw.mauve.opacity(0.90),
                            style: StrokeStyle(lineWidth: 1.25, dash: [3, 3])
                        )
                }
            }
        }
        .buttonStyle(.plain)
        .help("New Workspace in Group")
        .accessibilityLabel(Self.accessibilityLabel(forGroupNamed: groupName))
        .sidebarDrop(
            enabled: ownsDropDelegate && activeDragKind == .workspace && !isFiltering,
            delegate: SidebarEmptyWorkspaceDropDelegate(
                isFiltering: isFiltering,
                activeDragKind: activeDragKind,
                activeDragID: activeDragID,
                activeDragSourceIsPinned: activeDragSourceIsPinned,
                setIsTargeted: setDropTargeted,
                onAcceptDrop: onAcceptDrop,
                onDragRefreshed: onDragRefreshed,
                onDropEnded: {
                    clearDropTarget()
                    onDragEnded()
                },
                onDropExited: {
                    clearDropTarget()
                    onDragExited()
                }
            )
        )
        .onChange(of: activeDragKind) { _, kind in
            if kind != .workspace {
                clearDropTarget()
            }
        }
        .onChange(of: isFiltering) { _, filtering in
            if filtering {
                clearDropTarget()
            }
        }
    }

    private func setDropTargeted(_ targeted: Bool) {
        guard isDropTargeted != targeted else {
            return
        }

        isDropTargeted = targeted
    }

    private func clearDropTarget() {
        isDropTargeted = false
    }
}
