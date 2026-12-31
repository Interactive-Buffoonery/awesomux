import AwesoMuxCore
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

// A drop on its own row is valid even though it draws no insertion line.
private func updateReorderIndicator(
    candidate: Int?, sourceID: UUID?, orderedIDs: [UUID], setInsertionIndex: (Int?) -> Void
) -> Bool {
    guard let candidate else {
        setInsertionIndex(nil)
        return false
    }
    setInsertionIndex(
        SidebarInsertionResolver.visibleReorderInsertionIndex(
            candidateIndex: candidate, sourceID: sourceID, orderedIDs: orderedIDs))
    return true
}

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
            let provider = info.itemProviders(for: [UTType.utf8PlainText]).first
        else {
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
        return updateReorderIndicator(
            candidate: insertionIndex(for: info.location.y),
            sourceID: activeGroupDragSourceID,
            orderedIDs: groupIDs,
            setInsertionIndex: setInsertionIndex)
    }

    private func insertionIndex(for pointerY: CGFloat) -> Int? {
        SidebarInsertionResolver.insertionIndex(
            forDropY: pointerY,
            orderedIDs: groupIDs,
            frames: groupFrames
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
            && activeWorkspaceDragSourceGroupID == groupID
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
            let provider = info.itemProviders(for: [UTType.utf8PlainText]).first
        else {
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
        return updateReorderIndicator(
            candidate: insertionIndex(for: info.location.y),
            sourceID: activeWorkspaceDragSourceID,
            orderedIDs: sessionIDs,
            setInsertionIndex: setInsertionIndex)
    }

    private func insertionIndex(for pointerY: CGFloat) -> Int? {
        if let sourceID = activeWorkspaceDragSourceID,
            let index = SidebarWorkspaceReorderPreview.insertionIndex(
                forDropY: pointerY, sourceID: sourceID, currentInsertionIndex: currentInsertionIndex,
                orderedIDs: sessionIDs, frames: rowFrames
            )
        {
            return index
        }
        return SidebarInsertionResolver.insertionIndex(
            forDropY: pointerY,
            orderedIDs: sessionIDs,
            frames: rowFrames
        )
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
            info.hasItemsConforming(to: [UTType.utf8PlainText])
        else {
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
            let provider = info.itemProviders(for: [UTType.utf8PlainText]).first
        else {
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
            guard
                let targetIndex = SidebarInsertionResolver.workspacePostRemovalTargetIndex(
                    sourceID: item.sessionID,
                    dropPoint: dropPoint,
                    preRemovalIndex: preRemovalIndex,
                    orderedIDs: capturedPinnedIDs,
                    frames: capturedRowFrames
                )
            else {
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
        return updateReorderIndicator(
            candidate: insertionIndex(for: info.location.y),
            sourceID: activeWorkspaceDragSourceID,
            orderedIDs: pinnedSessionIDs,
            setInsertionIndex: setInsertionIndex)
    }

    private func insertionIndex(for pointerY: CGFloat) -> Int? {
        SidebarInsertionResolver.insertionIndex(
            forDropY: pointerY,
            orderedIDs: pinnedSessionIDs,
            frames: rowFrames
        )
    }
}

struct NewWorkspaceInGroupRow: View {
    let groupName: String
    let verticalPadding: CGFloat
    let onNewSessionInGroup: () -> Void

    /// Keep the compact row at the WCAG 2.5.8 pointer target minimum.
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
            .foregroundStyle(Color.awesoMux.textFaint)
            .padding(.horizontal, 8)
            .padding(.vertical, verticalPadding)
            .frame(
                maxWidth: .infinity,
                minHeight: Self.minimumPointerTargetHeight,
                alignment: .leading
            )
            .background(Color.awesoMux.surface.elevated.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help("New Workspace in Group")
        .accessibilityLabel(Self.accessibilityLabel(forGroupNamed: groupName))
    }
}
