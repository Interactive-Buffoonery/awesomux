import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension SidebarView {
    @MainActor
    struct WorkspaceList {
        let sidebar: SidebarView
        let snapshot: SidebarSnapshot
        let normalizedQuery: String
        let isFiltering: Bool
        let density: SidebarDensity
        let visibleRows: [SidebarVisibleRow]
        let displayedTitles: [TerminalSession.ID: String]
        let jumpIndexBySessionID: [TerminalSession.ID: Int]
        let markSeenSessionIDs: Set<TerminalSession.ID>
        let duplicateDisambiguationBySessionID: [TerminalSession.ID: SidebarDuplicateDisambiguation]

        private func outlineGroups(byID entryByGroupID: [SessionGroup.ID: SidebarGroupEntry]) -> [SidebarNativeOutlineView.Group] {
            sidebar.sessionStore.groups.map { group in
                SidebarNativeOutlineView.Group(
                    id: group.id,
                    name: group.name,
                    workspaces: (entryByGroupID[group.id]?.sessions ?? []).map {
                        entry in
                        SidebarNativeOutlineView.Workspace(
                            id: entry.session.id,
                            title: displayedTitles[entry.session.id] ?? entry.session.title,
                            path: entry.session.workingDirectory
                        )
                    }
                )
            }
        }
    }
}

extension SidebarView.WorkspaceList {
    var content: AnyView {
        let visibleGroupIDs = snapshot.entries.map { $0.group.id }
        // Computed once per render and captured by the preference-change
        // closure below, which would otherwise rebuild this set on every
        // layout pass during a drag.
        let visibleGroupIDSet = Set(visibleGroupIDs)
        let dragGroupFrames = sidebar.groupFrameCache.frames(
            stored: sidebar.groupFrames,
            isDragActive: sidebar.activeDragID != nil
        )
        let structuralAnimation: Animation? =
            sidebar.reduceMotion || isFiltering
            ? nil
            : .easeOut(duration: 0.12)

        let entryByGroupID = Dictionary(snapshot.entries.map { ($0.group.id, $0) }, uniquingKeysWith: { first, _ in first })
        let workspaceLocation = Dictionary(
            snapshot.entries.flatMap { entry in
                entry.sessions.enumerated().map { ($0.element.session.id, (entry.group.id, $0.offset)) }
            }, uniquingKeysWith: { first, _ in first })

        let makeGroupView = groupRenderer
        // Bound the existing workspace tree's type before choosing a sidebar mode.
        return AnyView(
            GeometryReader { scrollViewport in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: density.groupStackSpacing) {
                        if !snapshot.attention.isEmpty {
                            attentionSection
                        }

                        if !snapshot.pinned.isEmpty {
                            pinnedSection
                        }

                        if sidebar.sessionStore.groups.isEmpty,
                            !isFiltering,
                            sidebar.displayMode == .collapsed
                        {
                            CollapsedEmptySidebarAction(
                                onNewWorkspace: sidebar.addWorkspaceInCurrentContext,
                                focusRequestID: sidebar.emptyFocusRequestID
                            )
                        }

                        if !isFiltering, sidebar.displayMode != .collapsed {
                            SidebarNativeOutlineView(
                                groups: outlineGroups(byID: entryByGroupID),
                                collapsedIDs: sidebar.collapsedGroupIDs,
                                selectedID: sidebar.sessionStore.selectedSessionID,
                                select: { id in
                                    sidebar.isKeyboardNavigating = false
                                    sidebar.focusedRowTarget = nil
                                    if let session = sidebar.sessionStore.groups.flatMap(\.sessions).first(where: { $0.id == id }) {
                                        sidebar.selectSession(session)
                                    }
                                },
                                collapse: { id, collapsed in
                                    if collapsed { sidebar.collapsedGroupIDs.insert(id) } else { sidebar.collapsedGroupIDs.remove(id) }
                                },
                                moveWorkspace: { id, group, index in sidebar.moveSession(id, toGroupID: group, atIndex: index) },
                                moveGroup: { id, index in sidebar.moveGroup(id: id, preRemovalIndex: index) },
                                keyboardSelect: { id in
                                    sidebar.focusKeyboardTarget(.session(id), viaKeyboardNavigation: true)
                                },
                                keyboardFocusedKey: sidebar.nativeKeyboardFocusedKey,
                                incomingWorkspace: sidebar.activeDragKind == .workspace && !sidebar.activeWorkspaceDragSourceWasPinned
                                    ? sidebar.activeWorkspaceDragSourceID.flatMap { id in
                                        sidebar.activeDragID.map { WorkspaceDragItem(sessionID: id, dragID: $0) }
                                    } : nil,
                                dragActivityChanged: { kind in
                                    sidebar.nativeDragKind = kind
                                    if kind != nil {
                                        sidebar.onSidebarHover(true)
                                    } else if let inside = sidebar.resampleSidebarPointer() {
                                        sidebar.onSidebarHover(inside)
                                    }
                                },
                                activateGroup: { id in
                                    sidebar.isKeyboardNavigating = false
                                    sidebar.focusedRowTarget = .group(id)
                                },
                                createWorkspace: { id in
                                    if let entry = snapshot.entries.first(where: { $0.group.id == id }) {
                                        makeGroupView(entry).onNewSessionInGroup()
                                    }
                                },
                                rowSpacing: density.sessionStackSpacing,
                                content: { key in
                                    let entry: SidebarGroupEntry?
                                    switch key {
                                    case let .group(id), let .newWorkspace(id): entry = entryByGroupID[id]
                                    case let .workspace(id): entry = workspaceLocation[id].flatMap { entryByGroupID[$0.0] }
                                    }
                                    if let entry {
                                        var view = makeGroupView(entry)
                                        view.nativeRow = key
                                        if case let .workspace(id) = key { view.nativeWorkspaceOffset = workspaceLocation[id]?.1 }
                                        return AnyView(
                                            view
                                                .onMoveCommand { direction in
                                                    switch direction {
                                                    case .up: sidebar.moveKeyboardFocus(offset: -1, visibleRows: visibleRows)
                                                    case .down: sidebar.moveKeyboardFocus(offset: 1, visibleRows: visibleRows)
                                                    case .left:
                                                        if case let .group(id) = key { sidebar.collapsedGroupIDs.insert(id) }
                                                    case .right:
                                                        if case let .group(id) = key { sidebar.collapsedGroupIDs.remove(id) }
                                                    default: break
                                                    }
                                                }
                                                .onKeyPress(.home) {
                                                    sidebar.focusKeyboardTarget(
                                                        SidebarVisibleRows.firstTarget(in: visibleRows), viaKeyboardNavigation: true)
                                                    return .handled
                                                }
                                                .onKeyPress(.end) {
                                                    sidebar.focusKeyboardTarget(
                                                        SidebarVisibleRows.lastTarget(in: visibleRows), viaKeyboardNavigation: true)
                                                    return .handled
                                                }
                                                .onKeyPress(keys: [.return, .space], phases: .down) { press in
                                                    guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
                                                    return sidebar.activateNativeKeyboardRow(key)
                                                }
                                        )
                                    }
                                    return AnyView(EmptyView())
                                }
                            )
                        } else {
                            ForEach(snapshot.entries, id: \.group.id) { entry in
                                makeGroupView(entry)
                                    .background(
                                        GeometryReader { proxy in
                                            Color.clear
                                                .preference(
                                                    key: SidebarGroupFramePreferenceKey.self,
                                                    value: [
                                                        entry.group.id: proxy.frame(in: .named(sidebar.groupCoordinateSpaceName))
                                                    ]
                                                )
                                        }
                                    )
                            }
                        }

                        if SidebarSearchModePolicy.showsNoMatches(
                            isFiltering: isFiltering,
                            hasVisibleResults: !snapshot.entries.isEmpty
                                || !snapshot.pinned.isEmpty
                                || !snapshot.attention.isEmpty,
                            displayMode: sidebar.displayMode
                        ) {
                            EmptySidebarFilterView(
                                searchText: normalizedQuery,
                                onClear: sidebar.clearFilters
                            )
                        }
                    }
                    .scrollTargetLayout()
                    .coordinateSpace(name: sidebar.groupCoordinateSpaceName)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                    .frame(
                        maxWidth: .infinity,
                        minHeight: scrollViewport.size.height,
                        alignment: .topLeading
                    )
                    .contentShape(Rectangle())
                    .animation(structuralAnimation, value: visibleGroupIDs)
                    .onPreferenceChange(SidebarGroupFramePreferenceKey.self) { frames in
                        let visibleFrames = frames.filter { visibleGroupIDSet.contains($0.key) }
                        sidebar.groupFrameCache.update(visibleFrames)
                        // Keep the reader live so SwiftUI can coalesce preference
                        // emission; only the @State write is drag-gated while idle.
                        guard sidebar.activeDragID != nil else { return }
                        sidebar.groupFrames = visibleFrames
                    }
                    .onChange(of: sidebar.activeDragID) { _, dragID in
                        if dragID != nil {
                            sidebar.groupFrames = sidebar.groupFrameCache.frames(
                                stored: sidebar.groupFrames,
                                isDragActive: true
                            )
                        }
                    }
                    .onChange(of: visibleGroupIDs) { _, groupIDs in
                        let visibleIDs = Set(groupIDs)
                        sidebar.groupFrames = sidebar.groupFrames.filter { visibleIDs.contains($0.key) }
                        // Clear the held drop index on ANY change to the group
                        // list, not only when it shrinks past the index. A
                        // same-count reorder leaves an in-range-but-stale index
                        // pointing between different groups; dropUpdated will
                        // recompute it on the next hover.
                        if sidebar.groupDropIndex != nil {
                            sidebar.setGroupDropIndex(nil)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if sidebar.activeDragKind == .group,
                            !isFiltering,
                            let groupDropIndex = sidebar.groupDropIndex,
                            let originY = SidebarInsertionResolver.insertionY(
                                forInsertionIndex: groupDropIndex,
                                orderedIDs: visibleGroupIDs,
                                frames: dragGroupFrames,
                                spacing: density.groupStackSpacing
                            )
                        {
                            let clampedY = groupDropIndex == 0 ? max(0, originY) : originY
                            SidebarGroupInsertionIndicator(tint: Color.awesoMux.mauve)
                                .offset(y: clampedY - SidebarGroupInsertionIndicator.height / 2)
                                .allowsHitTesting(false)
                        }
                    }
                    .sidebarDrop(
                        // The stack owns group reordering across the viewport.
                        // A second delegate on each section could apply the move twice.
                        enabled: sidebar.activeDragKind == .group && !isFiltering,
                        delegate: SidebarGroupReorderDropDelegate(
                            groupIDs: visibleGroupIDs,
                            groupFrames: dragGroupFrames,
                            isFiltering: isFiltering,
                            activeDragKind: sidebar.activeDragKind,
                            activeDragID: sidebar.activeDragID,
                            activeGroupDragSourceID: sidebar.activeGroupDragSourceID,
                            setInsertionIndex: sidebar.setGroupDropIndex,
                            onMoveGroup: sidebar.moveGroup,
                            onDragRefreshed: sidebar.refreshSidebarDrag,
                            onDropEnded: sidebar.clearSidebarDragState,
                            onDropExited: {
                                sidebar.setGroupDropIndex(nil)
                                sidebar.scheduleSidebarDragStateClear()
                            }
                        )
                    )
                }
                .scrollPosition(
                    id: Binding(
                        get: { sidebar.focusedSearchSessionID },
                        set: { _ in }
                    ),
                    anchor: .center
                )
                .scrollClipDisabled(sidebar.displayMode == .collapsed)
            }
            // Per-keystroke score-driven reorders inside an active filter would
            // otherwise animate matched rows sliding under the user's finger.
            // Suppress animations on snapshot changes only while filtering;
            // group add/remove (the other animation source) is rare and not
            // visually noisy in this scope.
            .transaction { transaction in
                if isFiltering {
                    transaction.disablesAnimations = true
                }
            }
        )
    }
}

private struct CollapsedEmptySidebarAction: View {
    let onNewWorkspace: () -> Void
    let focusRequestID: Int

    var body: some View {
        Button(action: onNewWorkspace) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .bold))
                .frame(width: 40, height: 40)
                .foregroundStyle(Color.awesoMux.textFaint)
                .background(
                    Color.awesoMux.surface.elevated.opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(
                            Color.awesoMux.border2.opacity(0.75),
                            style: StrokeStyle(lineWidth: 0.75, dash: [3, 3])
                        )
                }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityHidden(true)
        .overlay {
            SidebarNewWorkspaceFocusTarget(
                focusRequestID: focusRequestID,
                focusIsActive: true,
                onActivate: onNewWorkspace
            )
            .frame(width: 40, height: 40)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
        .help("New Workspace")
    }
}
