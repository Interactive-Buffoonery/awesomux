import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

struct SidebarSessionTile: View {
    let session: TerminalSession
    let canMarkSeen: Bool
    let match: SessionMatch?
    let tint: ProjectTint
    let isActive: Bool
    let displayMode: SidebarWidthMode
    let isKeyboardFocused: Bool
    let showsSearchFocusCue: Bool
    let jumpIndex: Int?
    let hasBackgroundedFloatingWork: Bool
    let isPromotedInsertion: Bool
    let isPromotionPulseActive: Bool
    let isFiltering: Bool
    let duplicateDisambiguation: SidebarDuplicateDisambiguation?
    let indexInGroup: Int
    let sessionCountInGroup: Int
    /// Adjacent groups in the sidebar — drive bounded VoiceOver actions.
    let previousNeighborGroup: SessionGroup?
    let nextNeighborGroup: SessionGroup?
    /// All other groups (excluding the owner) for the context-menu picker.
    let otherGroups: [SessionGroup]
    let verticalPadding: CGFloat
    /// Snapshot of `appearance.tinted_high_contrast` (INT-645), passed by the
    /// caller instead of read from `@Environment(AppSettingsStore.self)` here:
    /// the OLD/NEW instances compared by `==` share the same store reference,
    /// so a live store read is permanently self-equal inside the
    /// `.equatable()` gate — the same trap `isKeyboardNavigatingValue`
    /// documents, proven live on macOS 15 (PR #428).
    let tintedHighContrast: Bool
    /// Same snapshot treatment for the jump-number setting: `jumpNumberDisplay`
    /// is a render-path read, so an in-tile store read stales behind the gate.
    let alwaysShowJumpNumbers: Bool
    /// False for sections whose order is derived rather than user-owned, so the
    /// Move Workspace Up/Down actions aren't offered where they'd no-op.
    var canReorderWithinGroup: Bool = true
    let onSelect: () -> Void
    let onNewSessionHere: () -> Void
    let onAcknowledge: () -> Void
    let onMoveWithinGroup: (Int) -> Void
    let onMoveToGroup: (SessionGroup.ID) -> Void
    let onClose: () -> Void
    let onClear: () -> Void
    let onRename: () -> Void
    let onSetEmoji: () -> Void
    let onRemoveEmoji: () -> Void
    let canMakeWorkspaceManaged: Bool
    let onMakeWorkspaceManaged: () -> Void
    let onToggleNotificationsMute: () -> Void
    let isPinned: Bool
    let onTogglePin: () -> Void
    /// Composed, already-localized phrase spoken to VoiceOver when this tile
    /// renders in a synthetic section (Pinned, Needs Input) — the audible twin
    /// of the pointer-only origin tooltip. The caller owns the wording, because
    /// each section names its own reason for lifting the row alongside the
    /// origin group. `nil` (the default) for in-group tiles, which have no
    /// separate origin to announce (INT-737).
    var originGroupPhrase: String?
    let onDragStarted: () -> UUID
    let onDragEnded: () -> Void
    let focusedRowTarget: FocusState<SidebarVisibleRowTarget?>.Binding
    /// Both copies of a row read the same live binding. Compare the captured
    /// value for the focus ring and use the binding only to clear it.
    let isKeyboardNavigatingValue: Bool
    /// Display-only title updates can leave the stored session title stale (#311).
    var liveTitles: LiveTitles = .unavailable
    @Binding var isKeyboardNavigating: Bool

    @State var isHovered = false
    @State var promotionPulseIsBright = false
    @State var promotionPulseTask: Task<Void, Never>?
    @State var isPeekVisible = false
    @State var peekTask: Task<Void, Never>?
    /// This row's box in the sidebar pane's `.global` space — handed to the
    /// `SidebarPeekModel` so `ContentView` can draw the peek card aligned with
    /// the tile, above the split. See `SidebarPeekModel`.
    @State private var tileFrame: CGRect = .zero
    @Environment(\.isNativeSidebarRow) private var isNativeSidebarRow
    @Environment(\.sidebarWorkspaceRotorNamespace) private var rotorNamespace
    @Environment(SidebarPeekModel.self) var peekModel
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(AppSettingsStore.self) private var appSettingsStore
    // Published from SidebarView.body onto the collapsed rail; relies on this
    // tile being a descendant of the sidebar (always true). Defaults to false.
    @Environment(\.isCommandKeyHeld) var isCommandKeyHeld

    /// The row plus its styling, gestures, focus, drag, and hover/peek
    /// tracking. Split out of `body` so the type-checker can handle each half
    /// of the modifier chain on its own — the combined chain times out.
    ///
    /// A native drag source owns pointer activation and authoritative drag-end
    /// callbacks; the SwiftUI tile retains keyboard and accessibility actions. The
    /// always-on below-tile jump digit is added via `.safeAreaInset` (in `body`)
    /// rather than wrapping the row — a wrapper changes the root view and broke
    /// the hover peek escape. `tileContent` stays the root.
    @ViewBuilder
    func interactiveTile(
        location: SidebarSessionLocation,
        rollup: SessionAgentRollup
    ) -> some View {
        focusableTile(location: location, rollup: rollup)
            // The peek card no longer lives here — it renders as a ContentView
            // overlay above the split (the rail pane clips to its bounds). We
            // only measure this row's frame where the peek can appear: the
            // collapsed rail (any workspace) and expanded multi-pane rows
            // (INT-538 expanded support). Single-pane expanded rows skip the
            // `.global` resolve — pure waste, the inline row already shows all.
            .background {
                if canPeek {
                    SidebarRowGeometry { tileFrame = $0 }
                }
            }
            .onHover { hovering in
                isHovered = hovering
                // Moving the pointer over a row is a pointer-modality signal —
                // hide the keyboard focus ring (it reappears on the next arrow).
                if hovering {
                    isKeyboardNavigating = false
                }
                updatePeekVisibility()
            }
            .onChange(of: isKeyboardFocused) { _, _ in
                updatePeekVisibility()
            }
            .onChange(of: displayMode) { _, _ in
                // Re-evaluate on a ⌘\ toggle even when the pointer never moves:
                // a single-pane peek must dismiss when the rail expands (the
                // full-width row restates it), while a multi-pane peek stays and
                // re-anchors to the now-wider row's edge. `updatePeekVisibility`'s
                // `canPeek` gate handles both.
                updatePeekVisibility()
            }
            .onChange(of: isPeekVisible) { _, visible in
                setPeekVisible(visible, location: location)
            }
            .onChange(of: tileFrame) { _, frame in
                peekModel.updateFrame(
                    for: session.id,
                    frame: frame,
                    position: appSettingsStore.appearance.value.sidebarPosition
                )
            }
            .onChange(of: session.peekRefreshKey) { _, _ in
                // Keep a live peek's content fresh — agent state / title / cwd can
                // change while the pointer rests on the rail tile. Keyed on the
                // peek's render projection, NOT `session` equality, so a shell
                // idle↔busy flip (excluded from `==`) still refreshes the card.
                refreshPeek()
            }
            // A display-only title write leaves `peekRefreshKey` untouched, so
            // the open card would keep naming panes by their last published
            // title while the pointer rests on the row (issue #311).
            .onChange(of: liveTitles) { _, _ in
                refreshPeek()
            }
            .onDisappear {
                isHovered = false
                cancelPeek()
                promotionPulseTask?.cancel()
                promotionPulseTask = nil
                peekModel.hide(for: session.id)
            }
            .transition(promotedInsertionTransition)
    }

    private func setPeekVisible(_ visible: Bool, location: SidebarSessionLocation) {
        if visible {
            peekModel.show(
                session: session,
                location: location,
                tint: tint,
                frame: tileFrame,
                position: appSettingsStore.appearance.value.sidebarPosition,
                liveTitles: liveTitles
            )
        } else if session.layout.paneCount > 1 {
            // Multi-pane card is hittable — graced hide so the pointer
            // can cross the rail→card gap to reach a row without the
            // card vanishing. The card's own hover cancels it.
            peekModel.requestHide(for: session.id)
        } else {
            peekModel.hide(for: session.id)
        }
    }

    private func focusableTile(location: SidebarSessionLocation, rollup: SessionAgentRollup) -> some View {
        tileContent(location: location, rollup: rollup)
            .padding(.horizontal, displayMode == .collapsed ? 0 : 10)
            .padding(.vertical, displayMode == .collapsed ? 0 : verticalPadding)
            .background(tileBackground)
            .overlay(tileBorder(rollup: rollup))
            .overlay(promotionPulseOverlay)
            .overlay(alignment: .leading) { activeRail }
            .awGlow(color: tint.hue.opacity(isActive ? 0.24 : 0), radius: 8)
            .contentShape(Rectangle())
            .onTapGesture {
                if isNativeSidebarRow {
                    isKeyboardNavigating = false
                    focusedRowTarget.wrappedValue = nil
                    onSelect()
                }
            }
            // Plain `.focusable()` (all interactions) is load-bearing: with
            // interactions restricted to `.activate`, programmatic
            // `focusedRowTarget` writes are silently DROPPED whenever the
            // system-wide "Keyboard navigation" setting is off (the macOS
            // default), killing sidebar keyboard nav. Verified with a probe
            // app (INT-652). The INT-652 click-focus fix lives in the tap
            // handler below instead.
            .focusable()
            .focused(focusedRowTarget, equals: .session(session.id))
            // Suppress the macOS system focus ring (the always-on blue outline
            // on the selected/focused row); the accent `awFocusRing` below is our
            // keyboard-focus indicator and is gated to keyboard navigation.
            .focusEffectDisabled()
            .sidebarRotorEntry(id: session.id, namespace: rotorNamespace)
            .awFocusRing(
                showsSearchFocusCue || (isKeyboardFocused && isKeyboardNavigatingValue),
                cornerRadius: AwRadius.panel
            )
            .overlay {
                SidebarWorkspaceDragSource(
                    activate: {
                        isKeyboardNavigating = false
                        // INT-652: the mouseDown parked focus on this row (click-to-
                        // focus). `onSelect` hands first responder to the terminal
                        // directly, so the row won't keep KEYBOARD focus — but the
                        // SwiftUI focus target would go stale (next arrow-key nav
                        // resuming from this row while a different workspace is
                        // selected). A click is a pointer-modality signal: clear it.
                        focusedRowTarget.wrappedValue = nil
                        onSelect()
                    },
                    begin: {
                        let dragID = onDragStarted()
                        guard let data = try? JSONEncoder().encode(WorkspaceDragItem(sessionID: session.id, dragID: dragID)) else {
                            onDragEnded()
                            return nil
                        }
                        return (data, onDragEnded)
                    }
                )
                .accessibilityHidden(true)
            }
            // Sibling overlay — avoids nested Button hit-test ambiguity.
            .overlay(alignment: .trailing) { closeButton }
            .overlay { jumpNumberOverlay }
    }
}

extension SidebarSessionTile {
    private func tileContent(
        location: SidebarSessionLocation,
        rollup: SessionAgentRollup
    ) -> some View {
        HStack(spacing: 10) {
            AgentTile(
                agent: rollup.winningAgentKind.awAgentIcon,
                state: rollup.state.awState,
                // Collapsed: the colored tile fills the full 40pt rail box
                // (no inset ring); expanded keeps the 32pt list-row icon.
                size: displayMode == .collapsed ? 40 : 32,
                badgeStyle: displayMode == .collapsed ? .collapsed : .full
            )
            .equatable()

            // Collapsed rail shows the icon only — no room for a title in a
            // 40pt column, and the centered icon must own the row so it sits
            // concentric with the selection border.
            if displayMode == .expanded {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if let emoji = session.emoji {
                            Text(emoji)
                                .awFont(AwFont.UI.label)
                                .lineLimit(1)
                                .frame(width: 20)
                                .clipped()
                                .accessibilityHidden(true)
                        }
                        titleText
                            .awFont(AwFont.UI.label)
                            .lineLimit(1)

                        if rollup.unreadTotal > 0 {
                            NotificationBadge(count: rollup.unreadTotal)
                        }
                    }

                    if displayMode == .expanded || isActive {
                        HStack(spacing: 6) {
                            if session.layout.visiblePaneCount > 1 {
                                Text("▮▮ \(session.layout.visiblePaneCount)")
                                    .awFont(AwFont.Mono.meta)
                                    .foregroundStyle(Color.aw.text)
                            }

                            if displayMode == .expanded {
                                locationMetadata(location: location)

                                if let duplicateDisambiguation {
                                    // The copy glyph marks matching workspaces, so the
                                    // ordinal isn't read against the group header's count.
                                    HStack(spacing: 2) {
                                        Image(systemName: "square.on.square")
                                        Text(duplicateDisambiguation.visibleLabel)
                                    }
                                    .awFont(AwFont.Mono.meta)
                                    .foregroundStyle(Color.aw.text)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(1)
                                }
                            }
                        }
                    }
                }
            }

            // Expanded-only: in collapsed the centered icon owns the row, so no
            // trailing spacer that would shove it off-center.
            if displayMode == .expanded {
                Spacer(minLength: 4)
            }

            // Collapsed mode conveys needs via the AgentTile badge and crowds
            // these 6pt dots in the 40pt row, so they render expanded-only.
            if displayMode == .expanded {
                if session.notificationsMuted {
                    // Muted state is spoken via rowAccessibilityLabel; the
                    // glyph is the sighted user's cue that banners/sound are
                    // off for this workspace while indicators stay live.
                    Image(systemName: "bell.slash")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.aw.text2)
                        .help("Notifications muted for this workspace")
                        .accessibilityHidden(true)
                }

                if hasBackgroundedFloatingWork {
                    // Teal-family status token signals "you have a hidden floating
                    // panel running work for this workspace." Stock `teal` fails
                    // Latte 1.4.11 against the tile (2.43:1); `status.floatingWork`
                    // is contrast-tuned. The dot is the sole visual carrier for
                    // sighted users; rowAccessibilityLabel is the sole carrier for
                    // assistive technology. Clears on re-summon.
                    Circle()
                        .fill(Color.aw.status.floatingWork)
                        .frame(width: 6, height: 6)
                        .help("Floating panel has running work in the background")
                        .accessibilityHidden(true)
                }

                if rollup.state.awState == .needs {
                    Circle()
                        .fill(Color.aw.status.needs)
                        .frame(width: 6, height: 6)
                        // State is already spoken via rowAccessibilityLabel;
                        // this dot is decorative, so hide it from VoiceOver.
                        .accessibilityHidden(true)
                }
            }

            if displayMode == .expanded {
                // Reserve trailing space for the sibling close button (overlay).
                Color.clear.frame(width: 24, height: 24)
            }
        }
        .frame(width: displayMode == .collapsed ? 40 : nil)
    }
}
