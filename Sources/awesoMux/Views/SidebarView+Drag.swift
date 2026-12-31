import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension SidebarView {

    /// Workspace move funnel for both drag drops and keyboard a11y actions.
    /// Mutates the store, then announces the landing position for VoiceOver.
    func moveSession(
        _ sessionID: TerminalSession.ID,
        toGroupID destinationGroupID: SessionGroup.ID,
        atIndex index: Int
    ) {
        var storedIndex = index
        if index != SessionStore.appendIndex {
            // Resolve from the live store: equatable tiles can retain their action closures.
            guard let group = sessionStore.groups.first(where: { $0.id == destinationGroupID }),
                let entry = computedSnapshot(query: "", isFiltering: false, titles: [:]).entries.first(where: {
                    $0.group.id == destinationGroupID
                }),
                let resolvedIndex = SidebarInsertionResolver.storedWorkspaceTargetIndex(
                    sourceID: sessionID, visibleTargetIndex: index,
                    visibleIDs: entry.sessions.map(\.session.id), storedIDs: group.sessions.map(\.id)
                )
            else { return }
            storedIndex = resolvedIndex
        }
        let previousOrder = sessionStore.groups.map { $0.sessions.map(\.id) }
        sessionStore.moveSession(
            id: sessionID,
            toGroupID: destinationGroupID,
            atIndex: storedIndex
        )
        if previousOrder != sessionStore.groups.map({ $0.sessions.map(\.id) }) {
            announceWorkspaceReorder(sessionID)
        }
    }

    /// Index-based group move (keyboard "Move Group Up/Down" a11y actions).
    /// The drag path uses `moveGroup(id:preRemovalIndex:)` instead.
    func moveGroup(fromIndex: Int, toIndex: Int) {
        // Capture the moving group's id before the mutation so the landing
        // position can be announced afterward.
        let movedGroupID =
            sessionStore.groups.indices.contains(fromIndex)
            ? sessionStore.groups[fromIndex].id
            : nil
        sessionStore.moveGroup(from: fromIndex, to: toIndex)
        if let movedGroupID {
            announceGroupReorder(movedGroupID)
        }
    }

    func moveGroup(id groupID: SessionGroup.ID, preRemovalIndex: Int) {
        guard let sourceIndex = sessionStore.groups.firstIndex(where: { $0.id == groupID }) else {
            return
        }
        let clampedPreRemovalIndex = max(0, min(preRemovalIndex, sessionStore.groups.count))
        let targetIndex = SidebarInsertionResolver.postRemovalTargetIndex(
            sourceIndex: sourceIndex,
            preRemovalIndex: clampedPreRemovalIndex
        )
        guard targetIndex != sourceIndex else {
            return
        }
        sessionStore.moveGroup(from: sourceIndex, to: targetIndex)
        announceGroupReorder(groupID)
    }

    /// VoiceOver announcement for a workspace landing at its new position.
    /// Reads the post-move position from the store so cross-group moves
    /// name the destination group too.
    private func announceWorkspaceReorder(
        _ sessionID: TerminalSession.ID
    ) {
        guard let announcement = Self.workspaceReorderAnnouncement(sessionID, in: sessionStore) else {
            return
        }
        accessibilityAnnouncer.announce(announcement)
    }

    /// Resolves after the structural mutation because moving a workspace
    /// synchronously refreshes its coarse box from current storage.
    static func workspaceReorderAnnouncement(
        _ sessionID: TerminalSession.ID,
        in sessionStore: SessionStore
    ) -> String? {
        guard
            let groupIndex = sessionStore.groups.firstIndex(where: {
                $0.sessions.contains(where: { $0.id == sessionID })
            }),
            let sessionIndex = sessionStore.groups[groupIndex].sessions
                .firstIndex(where: { $0.id == sessionID })
        else {
            return nil
        }
        let group = sessionStore.groups[groupIndex]
        let session = group.sessions[sessionIndex]
        let title = sessionStore.sidebarResolvedTitle(for: session.id) ?? session.displayTitle()
        return "Moved \(title) to position \(sessionIndex + 1) of \(group.sessions.count) in \(group.name)"
    }

    private func announceGroupReorder(_ groupID: SessionGroup.ID) {
        guard let index = sessionStore.groups.firstIndex(where: { $0.id == groupID }) else {
            return
        }
        let group = sessionStore.groups[index]
        accessibilityAnnouncer.announce(
            "Moved \(group.name) group to position \(index + 1) of \(sessionStore.groups.count)"
        )
    }

    /// Pinned-reorder funnel for both the drag drop and the tile's keyboard
    /// Move Up/Down actions (both route through `onMovePinned`). Mutates the
    /// store, then announces the landing position for VoiceOver — the pinned
    /// twin of `moveSession`, whose pinned path bypassed the announcer.
    func movePinnedSession(
        fromIndex: Int,
        toIndex: Int,
        displayedTitles: [TerminalSession.ID: String]
    ) {
        let movedID =
            sessionStore.pinnedSessionIDs.indices.contains(fromIndex)
            ? sessionStore.pinnedSessionIDs[fromIndex]
            : nil
        sessionStore.movePinnedSession(fromIndex: fromIndex, toIndex: toIndex)
        guard let movedID,
            let landedIndex = sessionStore.pinnedSessionIDs.firstIndex(of: movedID),
            let session = sessionStore.session(id: movedID)
        else {
            return
        }
        accessibilityAnnouncer.announce(
            "Moved \(sidebarTitle(for: session, displayedTitles: displayedTitles)) to position \(landedIndex + 1) of \(sessionStore.pinnedSessionIDs.count) in Pinned"
        )
    }

    func setGroupDropIndex(_ index: Int?) {
        if index != nil, activeDragID == nil {
            groupDropIndex = nil
            return
        }

        guard groupDropIndex != index else {
            return
        }

        groupDropIndex = index
    }

    func beginGroupDrag(_ groupID: SessionGroup.ID) -> UUID {
        beginSidebarDrag(.group, groupID: groupID, workspaceID: nil)
    }

    func beginWorkspaceDrag(_ workspaceID: TerminalSession.ID) -> UUID {
        let sourceGroupID = sessionStore.groups.first { group in
            group.sessions.contains { $0.id == workspaceID }
        }?.id
        // Freeze the source's pinned-ness now; a mid-drag ⌥⌘P must not change
        // which drop delegates accept this drag.
        activeWorkspaceDragSourceWasPinned = sessionStore.isPinned(workspaceID)
        return beginSidebarDrag(.workspace, groupID: sourceGroupID, workspaceID: workspaceID)
    }

    private func beginSidebarDrag(
        _ kind: SidebarDragKind,
        groupID: SessionGroup.ID?,
        workspaceID: TerminalSession.ID?
    ) -> UUID {
        let dragID = UUID()
        activeDragID = dragID
        activeDragKind = kind
        activeGroupDragSourceID = kind == .group ? groupID : nil
        activeWorkspaceDragSourceID = workspaceID
        activeWorkspaceDragSourceGroupID = kind == .workspace ? groupID : nil
        onSidebarHover(true)
        lastDragWatchdogRefresh = Date()
        scheduleSidebarDragStateClear(delay: SidebarDragStateTiming.activeTimeout)
        return dragID
    }

    func refreshSidebarDrag(_ kind: SidebarDragKind) {
        guard activeDragID != nil else {
            return
        }
        if activeDragKind != kind {
            activeDragKind = kind
        }
        guard kind != .workspace else { return }
        let now = Date()
        let clearIsSoon =
            sidebarDragClearDeadline.map {
                $0.timeIntervalSince(now) <= SidebarDragStateTiming.watchdogRefreshInterval
            } ?? true
        guard
            clearIsSoon
                || now.timeIntervalSince(lastDragWatchdogRefresh) >= SidebarDragStateTiming.watchdogRefreshInterval
        else {
            return
        }
        lastDragWatchdogRefresh = now
        scheduleSidebarDragStateClear(delay: SidebarDragStateTiming.activeTimeout)
    }

    /// The single source of truth for "what cleared drag state looks like".
    /// Both the immediate clear and the scheduled clear funnel through this
    /// so a future field can't be added to one path and forgotten in the
    /// other (which would leave a half-cleared drag).
    private func resetActiveDragState() {
        let wasDragActive = activeDragID != nil
        activeDragID = nil
        activeDragKind = nil
        activeGroupDragSourceID = nil
        activeWorkspaceDragSourceID = nil
        activeWorkspaceDragSourceGroupID = nil
        activeWorkspaceDragSourceWasPinned = false
        lastDragWatchdogRefresh = .distantPast
        sidebarDragClearDeadline = nil
        groupDropIndex = nil
        guard
            let pointerInside = resampleSidebarPointer(),
            SidebarDragPointerPolicy.clearPublication(
                wasDragActive: wasDragActive,
                resampledPointerInside: pointerInside
            ) != nil
        else { return }
        onSidebarHover(pointerInside)
    }

    func clearSidebarDragState() {
        dragClearScheduler.cancel()
        resetActiveDragState()
    }

    func scheduleSidebarDragStateClear() {
        scheduleSidebarDragStateClear(delay: SidebarDragStateTiming.exitTimeout)
    }

    func scheduleSidebarDragStateClear(delay: TimeInterval) {
        guard let delay = SidebarDragStateTiming.clearDelay(delay, for: activeDragKind) else {
            dragClearScheduler.cancel()
            sidebarDragClearDeadline = nil
            return
        }
        sidebarDragClearDeadline = Date().addingTimeInterval(delay)
        dragClearScheduler.schedule(after: delay) {
            resetActiveDragState()
        }
    }
}

enum SidebarDragStateTiming {
    // SwiftUI exposes no reliable drag-cancel callback for legacy .onDrag.
    // The active timeout exists ONLY to recover state if a drag is lost
    // (cancelled with no exit callback). It is refreshed on `dropUpdated`,
    // which fires on cursor motion — so a legitimate drag held stationary
    // over a target does NOT refresh it. Keep the window long enough that a
    // motionless-but-live drag can't outlast it; a stationary cursor is not
    // evidence of a lost drag, so erring large here is harmless.
    static let activeTimeout: TimeInterval = 120
    static let exitTimeout: TimeInterval = 0.18

    static func clearDelay(_ requestedDelay: TimeInterval, for kind: SidebarDragKind?) -> TimeInterval? {
        // Only the native end callback can distinguish a live workspace drag from a cancelled one.
        kind == .workspace ? nil : requestedDelay
    }

    static let watchdogRefreshInterval: TimeInterval = 0.75
}

@MainActor
final class SidebarDragClearScheduler {
    private var pendingTask: Task<Void, Never>?

    /// Schedules `action` to run on the main actor after `delay`, cancelling
    /// any prior pending clear. A `Task { @MainActor }` carries the isolation
    /// by construction — the action mutates SwiftUI `@State`, so proving it
    /// runs on the main actor (rather than relying on `DispatchQueue.main`
    /// being the same actor by convention) matters under Swift 6 strict
    /// concurrency.
    func schedule(after delay: TimeInterval, action: @MainActor @escaping () -> Void) {
        pendingTask?.cancel()
        pendingTask = Task { @MainActor in
            try? await ContinuousClock().sleep(for: .seconds(delay))
            guard !Task.isCancelled else {
                return
            }
            action()
        }
    }

    func cancel() {
        pendingTask?.cancel()
        pendingTask = nil
    }
}

/// Posts sidebar VoiceOver feedback for user-initiated navigation and reorder
/// actions. Debouncing a burst announces only the latest result. A no-op when
/// VoiceOver isn't running (no assistive client receives
/// `.announcementRequested`).
@MainActor
final class SidebarAccessibilityAnnouncer {
    private var pendingTask: Task<Void, Never>?

    func announce(_ message: String) {
        pendingTask?.cancel()
        pendingTask = Task { @MainActor in
            try? await ContinuousClock().sleep(for: .milliseconds(150))
            guard !Task.isCancelled else {
                return
            }
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
    }
}
