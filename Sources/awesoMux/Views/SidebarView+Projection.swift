import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension SidebarView {
    /// Builds only the query-dependent projection. The filter-independent agent
    /// roster lives in `SidebarActivitySection`, whose equatable boundary is
    /// keyed to the session tree rather than `searchText`.
    func computedSnapshot(
        query: String,
        isFiltering: Bool,
        titles: [TerminalSession.ID: String]
    ) -> SidebarSnapshot {
        let projection = Self.searchProjection(
            groups: sessionStore.groups,
            query: query,
            titles: titles
        )

        // Float pinned sessions into the synthetic Pinned section and drop
        // them from their origin groups. The empty-group trim (visible only
        // while filtering) folds into the projection's input here.
        let pinnedProjection = SidebarPinnedProjection.apply(
            entries: isFiltering
                ? projection.entries.filter { !$0.sessions.isEmpty }
                : projection.entries,
            pinnedSessionIDs: sessionStore.pinnedSessionIDs,
            isFiltering: isFiltering,
            searchTopMatch: projection.topMatch
        )

        guard sessionStore.needsInputSectionEnabled else {
            return SidebarSnapshot(
                entries: pinnedProjection.entries,
                attention: [],
                pinned: pinnedProjection.pinned,
                topMatchID: pinnedProjection.topMatch
            )
        }

        // Runs over the pinned projection's REDUCED entries, so a pinned
        // workspace is already absent and can never be lifted twice — that is
        // the whole of "pinned wins". Needs Attention renders above Pinned, so it
        // also gets the last word on the filter's top match.
        let attentionProjection = SidebarAttentionProjection.apply(
            entries: pinnedProjection.entries,
            liftedSessionIDs: sessionStore.liftedSessionIDs,
            isFiltering: isFiltering,
            searchTopMatch: pinnedProjection.topMatch
        )

        return SidebarSnapshot(
            entries: attentionProjection.entries,
            attention: attentionProjection.attention,
            pinned: pinnedProjection.pinned,
            topMatchID: attentionProjection.topMatch
        )
    }
}

extension SidebarView {

    /// Kept as one recognizable projection call so search-haystack additions
    /// remain localized (including agent-state tokens).
    ///
    /// `titles` is the body-level coarse-channel map: search must match the
    /// name the ROW shows, or a fuzzy match highlights — and a VoiceOver user
    /// hears — a string no visible row carries (issue #327).
    ///
    /// `internal` so the haystack can be exercised against a real store's
    /// `groups` — the search-after-a-display-only-title-write case (issue #311)
    /// has to run the SAME projection the body does, not a re-declared copy.
    static func searchProjection(
        groups: [SessionGroup],
        query: String,
        titles: [TerminalSession.ID: String] = [:]
    ) -> SidebarSearchProjection.Output {
        SidebarSearchProjection.project(
            groups: groups,
            query: query,
            haystacks: { session in
                SidebarSearchHaystacks(
                    title: titles[session.id] ?? session.title,
                    location: session.sidebarLocation.searchText,
                    agentState: SidebarAgentStateSearchToken(
                        agentState: session.effectiveChromeState
                    )
                )
            }
        )
    }

    func liftedRowActions(
        displayedTitles: [TerminalSession.ID: String]
    ) -> SidebarLiftedRowActions {
        SidebarLiftedRowActions(
            onSelect: selectSession,
            onTogglePin: { session in
                sessionStore.togglePin(sessionID: session.id)
            },
            onClose: {
                onCloseWorkspace(Self.workspaceActionSession($0, title: displayedTitles[$0.id]))
            },
            onClear: {
                onClearWorkspace(Self.workspaceActionSession($0, title: displayedTitles[$0.id]))
            },
            onRename: onRenameWorkspace,
            onSetEmoji: onSetWorkspaceEmoji,
            onRemoveEmoji: onRemoveWorkspaceEmoji,
            onAcknowledge: { session in
                sessionStore.markWorkspaceSeen(id: session.id)
            },
            onToggleNotificationsMute: { session in
                sessionStore.setNotificationsMuted(
                    id: session.id,
                    muted: !session.notificationsMuted
                )
            },
            canMakeWorkspaceManaged: canMakeWorkspaceManaged,
            onMakeWorkspaceManaged: onMakeWorkspaceManaged,
            onNewSessionHere: newSessionInLiftedOrigin,
            onMoveToGroup: { sessionID, destinationGroupID in
                moveSession(
                    sessionID,
                    toGroupID: destinationGroupID,
                    atIndex: SessionStore.appendIndex
                )
            }
        )
    }

    /// "New Workspace Here" from a lifted tile (Needs Attention or Pinned) lands the
    /// new workspace in the session's origin group, matching the in-group tile.
    private func newSessionInLiftedOrigin(_ session: TerminalSession) {
        guard
            let origin = sessionStore.groups.first(where: { group in
                group.sessions.contains { $0.id == session.id }
            })
        else {
            return
        }
        createSession {
            sessionStore.addSession(
                workingDirectory: session.workingDirectory,
                groupName: origin.name
            )
        }
    }

    /// Selects a workspace and hands keyboard focus to its active pane. Shared
    /// by the in-group tile path and the Pinned section so the INT-652
    /// first-responder handoff can't drift between them.
    func selectSession(_ session: TerminalSession) {
        sessionStore.selectedSessionID = session.id
        // Hand keyboard focus to the workspace's active pane directly (same
        // move as the command palette's jump). The mount-time vacancy reclaim
        // alone can't do this promptly here: the clicked row holds AppKit focus
        // and SwiftUI only reconciles it away ~0.5s later, which reads as a dead
        // keyboard (INT-652). One runloop hop so the switch render has mounted
        // the surface into the window first.
        let paneID = session.activePaneID
        DispatchQueue.main.async {
            guard let surface = ghosttyRuntime.cachedSurfaceView(for: paneID),
                let window = surface.window
            else {
                return
            }
            window.makeFirstResponder(surface)
        }
    }

    /// The title the sidebar row currently shows, including an older scored
    /// snapshot while a title search match owns its highlight ranges.
    func sidebarTitle(
        for session: TerminalSession,
        displayedTitles: [TerminalSession.ID: String]
    ) -> String {
        displayedTitles[session.id] ?? session.displayTitle()
    }

    /// Carries the caller-selected title through the existing callback type.
    /// App actions use the ID to refetch current mutable state; only this copied
    /// title is presentation provenance for sheets and announcements.
    static func workspaceActionSession(
        _ session: TerminalSession,
        title: String?
    ) -> TerminalSession {
        var actionSession = session
        actionSession.title = title ?? session.displayTitle()
        return actionSession
    }

    func toggleGroup(_ id: SessionGroup.ID) {
        if collapsedGroupIDs.contains(id) {
            collapsedGroupIDs.remove(id)
        } else {
            collapsedGroupIDs.insert(id)
        }
    }

    func clearFilters() {
        searchText = ""
    }
}
