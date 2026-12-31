import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension SidebarGroupHeaderRow {

    @ViewBuilder
    var groupAccessibilityActionsContent: some View {
        Button("New Workspace in Group") {
            onNewSessionInGroup()
        }

        Button("Connect via SSH…") {
            onConnectViaSSH(group)
        }

        Button("New Workspace Group…") {
            onNewGroup()
        }

        Button("Rename Workspace Group") {
            onRenameGroup()
        }

        // Mirror the Color submenu as a flat list of actions —
        // `.accessibilityActions` doesn't nest, so VoiceOver users
        // would otherwise have no path to set a group color. The
        // visual `.contextMenu` keeps the nested Color… submenu.
        //
        // Each action posts a WCAG 4.1.3 status announcement so VoiceOver confirms
        // the color change even when focus stays on the same header.
        if group.color != nil {
            Button("Clear Workspace Group Color") {
                setGroupColor(nil)
            }
        }
        ForEach(WorkspaceGroupColor.pickerCases, id: \.self) { color in
            if group.color != color {
                Button("Set Workspace Group Color to \(color.displayName)") {
                    setGroupColor(color)
                }
            }
        }

        // Group reorder is suppressed during filter, matching the
        // drag/drop gating. Filtering can hide intermediate groups,
        // so a Move Group action's notion of "up by one" against
        // the filtered projection wouldn't match the underlying
        // `sessionStore.groups` order it mutates. Also suppressed
        // when `currentGroupIndex` is nil (unresolved/dup-id row).
        if !isFiltering, let currentGroupIndex, currentGroupIndex > 0 {
            Button("Move Group Up") {
                onMoveGroup(currentGroupIndex, currentGroupIndex - 1)
            }
        }
        if !isFiltering, let currentGroupIndex, currentGroupIndex < totalGroupCount - 1 {
            Button("Move Group Down") {
                onMoveGroup(currentGroupIndex, currentGroupIndex + 1)
            }
        }

        // Omitted (rather than disabled) when inapplicable —
        // `.accessibilityActions` has no disabled state. Same
        // filtering + unresolved-row suppression as the context menu.
        if !isFiltering, currentGroupIndex != nil {
            Button(SidebarGroupClosePolicy.actionLabel) {
                onCloseGroup()
            }
        }

        // The only interactive-content peek in the app without a non-mouse
        // path otherwise — mirrors `SidebarSessionTile`'s per-pane jump
        // actions (`PanePeekItem`) for the group roster peek card. Gated on
        // `displayMode == .collapsed` only — matching `canPeek` exactly, the
        // same trigger the mouse-hover path uses. A group's own `isCollapsed`
        // doesn't matter here: in the collapsed rail, a group's own tiles
        // (when `isCollapsed` is false) render as bare numbered squares with
        // no name text, so there's no redundancy with the peek card either
        // way — unlike the expanded rail, where an uncollapsed group already
        // exposes each workspace as an ordinary focusable/actionable row.
        if displayMode == .collapsed {
            ForEach(
                SessionPeekItem.items(
                    for: sessions,
                    activeSessionID: selectedSessionID,
                    titles: displayedTitles
                )
            ) { item in
                Button(groupSessionJumpActionLabel(item)) {
                    peekModel.onSelectGroupSession?(group.id, item.id)
                }
            }
        }
    }

    /// VoiceOver twin of the mouse-only group roster peek card row — mirrors
    /// `SidebarSessionTile.paneJumpActionLabel`'s shape for a `SessionPeekItem`
    /// instead of a `PanePeekItem`, so a VoiceOver "Jump to X" action carries
    /// the same state a sighted user reads off the card row (agent, status,
    /// remote, unread, active).
    private func groupSessionJumpActionLabel(_ item: SessionPeekItem) -> String {
        var parts = ["Jump to \(item.title)", item.agentShortName, item.state.label]
        if item.locationText != nil {
            parts.append(item.accessibilityLocationText)
        }
        if item.unread > 0 {
            parts.append(LocalizedPluralStrings.sidebarNotifications(count: item.unread))
        }
        if item.isActive {
            parts.append("active workspace")
        }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    var groupCollapsedStatusDot: some View {
        if let state = collapsedGroupAttention.primaryState {
            StatusDot(state)
                .accessibilityHidden(true)
        }
    }

    var currentLegacyColor: WorkspaceGroupColor? {
        guard let color = group.color, !WorkspaceGroupColor.pickerCases.contains(color) else {
            return nil
        }
        return color
    }

    func setGroupColor(_ color: WorkspaceGroupColor?) {
        onSetGroupColor(color)
        if let color {
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Workspace group color set to \(color.displayName)",
                    comment:
                        "VoiceOver status message after setting a workspace group's color. The placeholder is a color name such as 'Teal' or 'Mauve'."
                )
            )
        } else {
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Workspace group color cleared",
                    comment: "VoiceOver status message after clearing a workspace group's color."
                )
            )
        }
    }

    /// WCAG 2.5.8 minimum pointer target for the X, before `textScaleFactor`
    /// scales it up. This X is the sole pointer path to closing a group, so
    /// the base can't sit under the minimum and lean on a scaled-up user
    /// setting to reach it.
    static let closeTargetBaseSize: CGFloat = 24

    // This X is the only pointer path to closing a group, so it can't be
    // discoverable by hover alone in the state where hover is the least
    // likely gesture: an expanded empty group rests it visible. Everywhere
    // else it stays a hover reveal over the count badge, and the context menu
    // "Close Group" plus the header's "Close Group" accessibility action
    // (`groupAccessibilityActionsContent`) remain always-available.
    var groupCloseButton: some View {
        Button(role: .destructive) {
            // Belt-and-braces with the opacity gate below: any activation path
            // that sidesteps pointer hit-testing (keyboard, or a future
            // synthesized action) still can't close a gated group.
            guard showsGroupCloseButton else { return }
            onCloseGroup()
        } label: {
            // Glyph + hit frame scale with the count badge (see
            // `textScaleFactor`) so a large text-size setting doesn't shrink
            // the X into a tiny mark beside a grown count (INT-237). The base
            // 9pt glyph is the X's own design size (the count renders at 11pt —
            // deliberately larger than the glyph); the frame is the POINTER
            // TARGET and carries the 24pt minimum. `textScaleFactor` is 1.0 at
            // 100%, so no scaling is applied there.
            Image(systemName: "xmark")
                .font(.system(size: 9 * textScaleFactor, weight: .bold))
                .frame(
                    width: Self.closeTargetBaseSize * textScaleFactor,
                    height: Self.closeTargetBaseSize * textScaleFactor
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // In the FKA focus order exactly while it is visible. An invisible X
        // that Tab can still reach and Space can still fire is the original
        // reason this was `focusable(false)`; a resting-visible X is ordinary
        // UI, and keyboard users get the same reach as the pointer.
        // (`accessibilityHidden` and `allowsHitTesting` do not remove a Button
        // from the FKA focus order — only `focusable` does.)
        .focusable(showsGroupCloseButton)
        .focused($isCloseButtonFocused)
        // Same treatment as the header row and the session tile: suppress the
        // system ring and draw the accent one. macOS draws its ring OUTSIDE the
        // focused view's frame, and this X is a trailing overlay on a header
        // that has bottom padding but no top padding — so the system ring's top
        // edge landed outside the row and was clipped. `awFocusRing` strokes
        // inset, so it cannot overflow whatever bounds it lands in.
        //
        // This only became visible when the X joined the focus order: it was
        // `.focusable(false)` before, so it never drew a ring to clip.
        .focusEffectDisabled()
        // Gated on focus alone, unlike the row rings, which also require
        // `isKeyboardNavigating`. That flag is set only by explicit arrow /
        // Home / End navigation over `focusedRowTarget`, and the X is not in
        // that model — requiring it here would mean Tab lands on the X with no
        // ring at all. Nor is the flag needed as a mouse guard the way it is
        // for a row: a click on this X closes the group, so there is no state
        // where it sits focused and unclicked after a pointer interaction.
        .awFocusRing(isCloseButtonFocused, cornerRadius: 6)
        .foregroundStyle(Color.awesoMux.text)
        // Hidden-but-present (not `if`-removed) so the hover morph doesn't
        // insert/remove views.
        .opacity(showsGroupCloseButton ? 1 : 0)
        .allowsHitTesting(showsGroupCloseButton)
        .accessibilityHidden(true)
        // Emptied while hidden — AppKit skips empty tooltips, so the count
        // badge can't pop a close tooltip in the states where the X never
        // shows (filtering, unresolved row, collapsed rail).
        // "Close Group" matches the context menu and VoiceOver action names
        // for the same operation (consistent identification).
        .help(showsGroupCloseButton ? SidebarGroupClosePolicy.actionLabel : "")
    }

    var groupAccessibilityValue: String {
        let disclosure = isCollapsed ? "Collapsed" : "Expanded"
        // Collapsed drops the rows from the accessibility tree, taking the
        // per-session state a VoiceOver user would otherwise hear with them.
        // Surface the aggregate here instead — the audible twin of the visible
        // collapsed-only header dot. Expanded omits it: the rows carry it, and
        // repeating it on the header would just be double-speak.
        let statePhrase = isCollapsed ? collapsedStatePhrase : ""
        guard let currentGroupIndex else {
            return disclosure + statePhrase
        }
        return "\(disclosure)\(statePhrase), group \(currentGroupIndex + 1) of \(totalGroupCount)"
    }

    /// Aggregate attention rollup for a collapsed group, shared by the wide-mode
    /// header dot (`groupCollapsedStatusDot`), the rail glyph badge
    /// (`RailGroupAttentionBadge`), and the VoiceOver phrase
    /// (`collapsedStatePhrase`) so all three agree on *which* states are present
    /// and which one wins. Each surface still renders differently — the wide
    /// `StatusDot` vs the rail glyph badge are deliberately distinct visuals —
    /// but the underlying signal they read can't drift between them.
    ///
    /// `.output` is intentionally excluded: it's a passive "there's output"
    /// state, not a group-level attention cue (it still shows in the footer's
    /// global overview). Add it here *and* to every consumer, or the channels
    /// drift apart.
    var collapsedGroupAttention: CollapsedGroupAttention {
        var summary = CollapsedGroupAttention()
        for session in sessions {
            switch session.chromeAwState {
            case .needs: summary.needs += 1
            case .error: summary.error += 1
            case .thinking: summary.thinking += 1
            default: break
            }
        }
        return summary
    }

    /// VoiceOver twin of the visible collapsed-only signal. Voices the same
    /// states the badge/dot render so spoken and visual stay in lockstep.
    private var collapsedStatePhrase: String {
        let attention = collapsedGroupAttention
        var parts: [String] = []
        if attention.needs > 0 {
            parts.append(LocalizedPluralStrings.sidebarAgentsNeedInput(count: attention.needs))
        }
        if attention.error > 0 {
            parts.append(LocalizedPluralStrings.sidebarErrors(count: attention.error))
        }
        if attention.thinking > 0 {
            parts.append("\(attention.thinking) thinking")
        }
        return parts.isEmpty ? "" : ", " + parts.joined(separator: ", ")
    }

    /// macOS SwiftUI `Menu` items strip `.foregroundStyle()` from `Image`
    /// icons and re-color them in the menu text color — so an earlier
    /// attempt that used `Image(systemName: "circle.fill").foregroundStyle(swatch)`
    /// rendered every swatch in white. `Text` glyphs DO preserve per-segment
    /// foreground colour through Menu's styling pass, so the swatch is a
    /// Unicode bullet inside a colored `Text`, concatenated with the title.
    /// `swatch == nil` is the "Default" option — rendered as a hollow circle in
    /// the muted text tone.
    func colorMenuLabel(_ title: String, swatch: Color?, isSelected: Bool) -> Text {
        let bullet: Text
        if let swatch {
            bullet = Text("●  ").foregroundStyle(swatch)
        } else {
            bullet = Text("○  ").foregroundStyle(Color.awesoMux.text3)
        }
        return bullet + Text(isSelected ? "\(title) ✓" : title)
    }
}
