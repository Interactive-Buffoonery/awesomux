import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

extension SidebarSessionTile {

    var body: some View {
        let location = session.sidebarLocation
        // One rollup walk per render: the icon, chrome state, border, and
        // accessibility label all derive from the same winning pane. Computing
        // it once here (instead of in `tileContent`, `tileBorder`, and
        // `rowAccessibilityLabel` separately) also keeps the three reads on a
        // single `now`, so a state that flips mid-render can't render
        // inconsistently across them.
        let rollup = session.agentRollup()
        // Keep the context-menu and inset expressions separate. Combining this
        // modifier chain exceeds Swift's type-checking budget for the view.
        let labeledTile = interactiveTile(location: location, rollup: rollup)
            .contextMenu {
                contextMenuContent
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(rowAccessibilityLabel(location: location, rollup: rollup))
            .accessibilityValue(rowAccessibilityValue)
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(isActive ? [.isSelected] : [])

        let tile =
            labeledTile
            // Default VoiceOver activation (VO+space). Refactoring off
            // `Button(action: onSelect)` to free `.onDrag` removed the
            // built-in button activation, so without this the row's primary
            // "select this workspace" action is unreachable for assistive
            // tech users — they can invoke rename/close/new (named actions
            // below) but not the row's main purpose. Match the same fix on
            // the group header.
            .accessibilityAction { onSelect() }
            .accessibilityAction(named: "Rename Workspace") {
                onRename()
            }
            .accessibilityAction(named: "Close Workspace") {
                onClose()
            }
            .accessibilityAction(named: "Clear Workspace") {
                onClear()
            }
            .accessibilityAction(named: "New Workspace Here") {
                onNewSessionHere()
            }
            .accessibilityAction(named: muteMenuTitle) {
                onToggleNotificationsMute()
            }
            .accessibilityAction(named: pinMenuTitle) {
                onTogglePin()
            }
            .accessibilityActions {
                Button(emojiMenuTitle) {
                    onSetEmoji()
                }
                if session.emoji != nil {
                    Button(String(localized: "Remove Emoji", comment: "Clears the workspace emoji badge.")) { onRemoveEmoji() }
                }
                // Per-pane jump targets — the keyboard/VoiceOver parity for the
                // mouse-only hover peek card. The card is a transient
                // floating overlay unreachable by assistive tech; these named
                // actions on the focusable tile give every pane a reachable jump.
                // Reuse the same wired closure the card's row clicks use, so select
                // + focus + per-pane ack stays identical across mouse and VoiceOver.
                if session.layout.paneCount > 1 {
                    ForEach(PanePeekItem.items(for: session, liveTitles: liveTitles)) { item in
                        Button(paneJumpActionLabel(item)) {
                            peekModel.onSelectPane?(session.id, item.id)
                        }
                    }
                }
                // Reorder actions are suppressed during filter, matching the
                // drag/drop gating. `indexInGroup` here counts the filtered
                // entries (not the full `group.sessions`), so a Move Up/Down
                // under filter would mutate the underlying array against an
                // index from the projected view — landing the workspace at
                // the wrong slot relative to hidden rows.
                if canReorderWithinGroup, !isFiltering, indexInGroup > 0 {
                    Button("Move Workspace Up") {
                        onMoveWithinGroup(indexInGroup - 1)
                    }
                }
                if canReorderWithinGroup, !isFiltering, indexInGroup < sessionCountInGroup - 1 {
                    Button("Move Workspace Down") {
                        // moveSession's atIndex is post-removal, so "down by one"
                        // in current visible terms maps to indexInGroup + 1.
                        onMoveWithinGroup(indexInGroup + 1)
                    }
                }
                // Bounded "previous / next group" only — avoids the N×groups
                // rotor explosion. Full routing lives in the context menu's
                // "Move to Group…" submenu for mouse users; VoiceOver users
                // can also use the submenu via the context menu rotor.
                if !isFiltering, let previousGroup = previousNeighborGroup {
                    Button("Move to Previous Group (\(previousGroup.name))") {
                        onMoveToGroup(previousGroup.id)
                    }
                }
                if !isFiltering, let nextGroup = nextNeighborGroup {
                    Button("Move to Next Group (\(nextGroup.name))") {
                        onMoveToGroup(nextGroup.id)
                    }
                }
            }
        let accessibleTile = managedConversionAccessibilityAction(tile)
        // Always-on jump digit below the tile (collapsed + setting on). Uses
        // safeAreaInset so it adds layout below without wrapping the row root.
        let insetTile = accessibleTile.safeAreaInset(edge: .bottom, spacing: 0) {
            jumpNumberBelow
        }

        return
            insetTile
            .onChange(of: isPromotionPulseActive, initial: true) { _, active in
                updatePromotionPulse(active: active)
            }
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        Button("New Workspace Here") {
            onNewSessionHere()
        }

        Button("Rename Workspace...") {
            onRename()
        }

        Button(emojiMenuTitle) {
            onSetEmoji()
        }

        if session.emoji != nil {
            Button(String(localized: "Remove Emoji", comment: "Clears the workspace emoji badge.")) { onRemoveEmoji() }
        }

        Button("Make Active Pane Managed…") {
            onMakeWorkspaceManaged()
        }
        .disabled(!canMakeWorkspaceManaged)

        if canMarkSeen {
            Button("Mark Workspace as Seen") {
                onAcknowledge()
            }
        }

        Button(muteMenuTitle) {
            onToggleNotificationsMute()
        }

        Button(pinMenuTitle) {
            onTogglePin()
        }

        if !otherGroups.isEmpty {
            Divider()

            Menu("Move to Group…") {
                ForEach(otherGroups, id: \.id) { other in
                    Button(other.name) {
                        onMoveToGroup(other.id)
                    }
                }
            }
        }

        Divider()

        Button("Close Workspace", role: .destructive) {
            onClose()
        }

        // Separated: Close is undoable (reopen), Clear is permanent —
        // don't let two same-styled destructive rows sit shoulder to
        // shoulder for a misclick (INT-282).
        Divider()

        Button("Clear Workspace", role: .destructive) {
            onClear()
        }
    }

    @ViewBuilder
    private func managedConversionAccessibilityAction<Content: View>(_ content: Content) -> some View {
        if canMakeWorkspaceManaged {
            content.accessibilityAction(named: "Make Active Pane Managed…") {
                onMakeWorkspaceManaged()
            }
        } else {
            content
        }
    }

    private var emojiMenuTitle: String {
        session.emoji == nil
            ? String(localized: "Set Emoji…", comment: "Opens the emoji editor for a workspace with no emoji.")
            : String(localized: "Replace Emoji…", comment: "Opens the emoji editor to replace the workspace emoji.")
    }

    /// Context-menu title and named accessibility action for the per-workspace
    /// notification mute toggle (INT-598). One string for both so mouse and
    /// VoiceOver users see the same verb.
    private var muteMenuTitle: String {
        session.notificationsMuted
            ? String(
                localized: "Unmute Notifications",
                comment: "Sidebar workspace context-menu action that re-enables macOS notifications for the workspace.")
            : String(
                localized: "Mute Notifications",
                comment: "Sidebar workspace context-menu action that silences macOS notifications for the workspace.")
    }

    /// Context-menu title and named accessibility action for pinning this
    /// workspace to the top of the sidebar (INT-737). One string for both so
    /// mouse and VoiceOver users see the same verb.
    private var pinMenuTitle: String {
        isPinned
            ? String(
                localized: "Unpin",
                comment:
                    "Sidebar workspace context-menu action that removes the workspace from the pinned section, returning it to its group.")
            : String(localized: "Pin", comment: "Sidebar workspace context-menu action that pins the workspace to the top of the sidebar.")
    }

    /// Whether this row can show a peek card at all, independent of hover.
    /// Collapsed rail: any workspace (summary or multi-pane list). Expanded:
    /// only multi-pane workspaces — the full-width single-pane row already
    /// shows everything inline, so a card there would just restate it.
    var canPeek: Bool {
        displayMode == .collapsed || session.layout.paneCount > 1
    }
}

extension SidebarSessionTile {

    /// Re-publishes this row's peek content. Id-guarded inside the model, so
    /// calling it for a row that doesn't own the card is a no-op.
    func refreshPeek() {
        peekModel.refresh(
            session: session,
            location: session.sidebarLocation,
            tint: tint,
            liveTitles: liveTitles
        )
    }

    func updatePeekVisibility() {
        guard canPeek,
            isHovered || isKeyboardFocused
        else {
            cancelPeek()
            return
        }

        guard !isPeekVisible else {
            return
        }

        peekTask?.cancel()
        peekTask = Task { @MainActor in
            try? await ContinuousClock().sleep(for: .milliseconds(180))
            guard !Task.isCancelled else {
                return
            }
            if reduceMotion {
                isPeekVisible = true
            } else {
                withAnimation(.easeOut(duration: 0.12)) {
                    isPeekVisible = true
                }
            }
        }
    }

    func cancelPeek() {
        peekTask?.cancel()
        peekTask = nil
        guard isPeekVisible else {
            return
        }
        if reduceMotion {
            isPeekVisible = false
        } else {
            withAnimation(.easeOut(duration: 0.08)) {
                isPeekVisible = false
            }
        }
    }

}
