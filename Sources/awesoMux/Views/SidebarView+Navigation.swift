import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension SidebarView {

    /// Selection can land inside a collapsed group via more than notification
    /// clicks (⌘+number, prev/next workspace) — expanding here covers all of them
    /// from one place instead of each caller.
    func revealInOriginGroup(_ sessionID: TerminalSession.ID?) {
        guard let sessionID,
            let group = sessionStore.groups.first(where: { group in
                group.sessions.contains { $0.id == sessionID }
            })
        else {
            return
        }
        // A pinned or lifted session renders in a synthetic section, not its
        // origin group; silently expanding that origin group would be a
        // surprising side effect (especially on the collapsed rail). Gated on
        // the setting so the default configuration keeps its old behavior.
        // The store's list already resolves the setting, the sticky, and
        // pinned precedence — re-deriving membership here could disagree
        // with the section actually on screen.
        let isLifted = sessionStore.liftedSessionIDs.contains(sessionID)
        guard !sessionStore.isPinned(sessionID), !isLifted else {
            return
        }
        collapsedGroupIDs.remove(group.id)
    }

    func handleFocusRequest(_ requestID: UUID?, visibleRows: [SidebarVisibleRow]) {
        if requestID != nil {
            ShortcutDiagnostics.log("stage=sidebarView receivedFocusRequest=true")
            if displayMode == .collapsed {
                ShortcutDiagnostics.log("stage=sidebarView action=focusRail")
                if let target = defaultSidebarFocusTarget(in: visibleRows) {
                    focusKeyboardTarget(target)
                } else {
                    focusedRowTarget = nil
                    emptyFocusRequestID += 1
                }
                return
            }

            guard !searchFieldAppearsFocused else {
                ShortcutDiagnostics.log("stage=sidebarView action=focusSearch skipped=alreadyFocused")
                return
            }

            // @FocusState won't re-fire if it already reads `true` (e.g. the
            // chord arrives while SwiftUI thinks the field is focused but the
            // AppKit field editor isn't first responder). Reset to false, then
            // re-assert true on the next runloop tick so SwiftUI re-applies
            // first responder even from the already-"focused" state.
            isSearchFocused = false
            DispatchQueue.main.async {
                ShortcutDiagnostics.log("stage=sidebarView action=focusSearch")
                isSearchFocused = true
            }
        }
    }

    private var searchFieldAppearsFocused: Bool {
        isSearchFocused && NSApp.keyWindow?.firstResponder is NSTextView
    }

    func focusNewWorkspaceAfterEmptyTransition(_ wasEmpty: Bool, _ isEmpty: Bool) {
        guard !wasEmpty, isEmpty else { return }
        DispatchQueue.main.async {
            guard sessionStore.groups.isEmpty else { return }
            focusedRowTarget = nil
            emptyFocusRequestID += 1
        }
    }

    // The palette shortcut is user-rebindable; resolve the live binding so the
    // rail tooltip tracks Settings instead of advertising a stale ⌘K.
    private var paletteShortcutSymbol: String {
        KeyboardShortcutCatalog.commandPaletteDisplaySymbol(
            keyboard: appSettingsStore.keyboard.value
        )
    }

    @ViewBuilder
    func searchHeader(
        topMatchID: TerminalSession.ID?,
        searchResultIDs: [TerminalSession.ID],
        displayedTitles: [TerminalSession.ID: String]
    ) -> some View {
        if displayMode == .collapsed {
            collapsedSearchHeader
        } else {
            expandedSearchHeader(
                topMatchID: topMatchID,
                searchResultIDs: searchResultIDs,
                displayedTitles: displayedTitles
            )
        }
    }

    private var collapsedSearchHeader: some View {
        VStack(spacing: 6) {
            Button {
                onToggleCommandPalette()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.awesoMux.railText)
            // Same family as a workspace tile's fill (SidebarSessionTile.swift
            // tileBackground), dimmed a notch so search reads as a utility
            // control rather than "one more workspace" next to the actual
            // tiles below it.
            .background(Color.awesoMux.surface.elevated.opacity(0.6), in: RoundedRectangle(cornerRadius: AwRadius.panel))
            .accessibilityLabel("Search")
            .accessibilityHint("Opens the command palette to search workspaces and actions.")
            .help("Search workspaces and actions (\(paletteShortcutSymbol))")

            NewWorkspaceMenuButton(
                size: 40,
                cornerRadius: AwRadius.panel,
                restFill: Color.awesoMux.surface.elevated.opacity(0.6),
                menu: newWorkspaceMenu
            )
            .equatable()
        }
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    private func expandedSearchHeader(
        topMatchID: TerminalSession.ID?,
        searchResultIDs: [TerminalSession.ID],
        displayedTitles: [TerminalSession.ID: String]
    ) -> some View {
        let searchHelp = SidebarAgentStateSearchToken.localizedSearchHelp()

        return HStack(spacing: 8) {
            searchInput(topMatchID: topMatchID, searchResultIDs: searchResultIDs, displayedTitles: displayedTitles, searchHelp: searchHelp)
            if isWorkspacesMode {
                NewWorkspaceSplitButton(
                    restFill: Color.awesoMux.surface.elevated,
                    menu: newWorkspaceMenu,
                    primaryFocusRequestID: emptyFocusRequestID,
                    primaryFocusIsActive: sessionStore.groups.isEmpty
                )
                .equatable()
            } else {
                NewWorkspaceMenuButton(
                    size: AwSpacing.searchFieldHeight,
                    cornerRadius: 7,
                    restFill: Color.awesoMux.surface.elevated,
                    menu: newWorkspaceMenu,
                    forAgents: true
                )
                .equatable()
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.awesoMux.border2, lineWidth: 0.5)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private func searchInput(
        topMatchID: TerminalSession.ID?, searchResultIDs: [TerminalSession.ID],
        displayedTitles: [TerminalSession.ID: String], searchHelp: String
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.awesoMux.railText)
                .accessibilityHidden(true)

            SidebarSearchField(
                text: $searchText,
                isFocused: $isSearchFocused,
                isEnabled: activeDragID == nil,
                accessibilityHelp: searchHelp,
                onMoveFocus: { offset in
                    moveSearchFocus(
                        offset: offset,
                        searchResultIDs: searchResultIDs,
                        displayedTitles: displayedTitles
                    )
                },
                onSubmit: {
                    commitSearchSelection(topMatchID: topMatchID)
                },
                onEscape: {
                    if !searchText.isEmpty {
                        searchText = ""
                        return true
                    }
                    return false
                }
            )

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.awesoMux.railText)
                .accessibilityLabel("Clear search")
                .help("Clear Search")
            }
        }
        .frame(minHeight: AwSpacing.searchFieldHeight)
        .padding(.horizontal, 10)
        .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
    }
}
