import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension SidebarGroupHeaderRow {

    @ViewBuilder
    func groupHeader(
        isHighContrast: Bool,
        groupTintMarkerSize: CGFloat
    ) -> some View {
        if displayMode == .collapsed {
            railHeader(isHighContrast: isHighContrast)
        } else {
            HStack(spacing: 8) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    .frame(width: 8)
                    // Functional collapse cue on mantle — text3 is ~2.63:1 Latte.
                    .foregroundStyle(Color.awesoMux.railText)

                RoundedRectangle(cornerRadius: isHighContrast ? 2 : 1)
                    .fill(tint.hue)
                    .frame(width: groupTintMarkerSize, height: groupTintMarkerSize)
                    .overlay {
                        if isHighContrast {
                            RoundedRectangle(cornerRadius: 2)
                                .stroke(Color.awesoMux.dividerRestHC, lineWidth: 0.75)
                        }
                    }
                    .awGlow(color: tint.hue.opacity(0.7), radius: 4)

                Text(group.name)
                    .awFont(AwFont.Mono.kicker)
                    .tracking(1)
                    .textCase(.uppercase)
                    // railText clears AA on mantle; stock text2 is 4.06:1 Latte.
                    .foregroundStyle(Color.awesoMux.railText)
                    .lineLimit(1)

                if let location = executionPresentation.visibleText {
                    Text(location)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.railText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                if isCollapsed {
                    groupCollapsedStatusDot
                }

                Text("\(sessions.count)")
                    .awFont(AwFont.Mono.meta)
                    // Workspace count is meaningful text on mantle; textFaint is
                    // ~2.14:1 Latte. Hierarchy stays via font size, not faint color.
                    .foregroundStyle(Color.awesoMux.railText)
                    .monospacedDigit()
                    // Hidden (not removed) while the close X overlays this slot, so
                    // the header's layout never shifts on hover.
                    .opacity(showsGroupCloseButton ? 0 : 1)
            }
        }
    }

    private func railHeader(isHighContrast: Bool) -> some View {
        VStack(spacing: 5) {
            RoundedRectangle(cornerRadius: isHighContrast ? 2 : 1.5)
                .fill(tint.hue)
                .frame(width: 14, height: isHighContrast ? 3.5 : 2.5)
                .overlay {
                    if isHighContrast {
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(Color.awesoMux.dividerRestHC, lineWidth: 0.75)
                    }
                }
                .awGlow(color: tint.hue.opacity(0.7), radius: 4)

            if isCollapsed {
                // The group's own rows (and their per-tile badges) are hidden
                // while collapsed, so roll the hidden attention states up onto
                // the rail header — otherwise a needing workspace is invisible
                // until the user guesses which group to expand (INT-261).
                if let state = collapsedGroupAttention.primaryState {
                    RailGroupAttentionBadge(state: state)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    // Functional expand cue on mantle — needs 1.4.11 3:1.
                    // textFaint is ~2.14:1 Latte; railText clears with room.
                    .foregroundStyle(Color.awesoMux.railText)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: 40)
        // The hover hit area comes from this reserved height, not
        // contentShape; a smaller minimum leaves dead zones around the bar.
        .frame(minHeight: 26)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    // Extracted out of `body`'s modifier chain — the compiler
    // times out type-checking the whole chain as one expression once it grows
    // past ~a dozen modifiers; splitting the menu content into its own
    // `@ViewBuilder` var gives it a separate, fast-to-check expression.
    @ViewBuilder
    var groupContextMenuContent: some View {
        Button("New Workspace in Group") {
            onNewSessionInGroup()
        }

        Button("Connect via SSH…") {
            onConnectViaSSH(group)
        }

        Button("New Workspace Group…") {
            onNewGroup()
        }

        Button("Rename Workspace Group…") {
            onRenameGroup()
        }

        Menu("Color…") {
            Button {
                setGroupColor(nil)
            } label: {
                colorMenuLabel("Default", swatch: nil, isSelected: group.color == nil)
            }
            .accessibilityAddTraits(group.color == nil ? [.isSelected] : [])

            if let legacyColor = currentLegacyColor {
                Button {
                } label: {
                    colorMenuLabel(
                        legacyColor.displayName,
                        swatch: ProjectTint.color(for: legacyColor),
                        isSelected: true
                    )
                }
                .disabled(true)
                .accessibilityAddTraits(.isSelected)
            }

            ForEach(WorkspaceGroupColor.pickerCases, id: \.self) { color in
                Button {
                    setGroupColor(color)
                } label: {
                    colorMenuLabel(
                        color.displayName,
                        swatch: ProjectTint.color(for: color),
                        isSelected: group.color == color
                    )
                }
                .accessibilityAddTraits(group.color == color ? [.isSelected] : [])
            }
        }
        // Announce the currently-selected color on the submenu trigger
        // so VoiceOver users hear it without opening the submenu.
        .accessibilityValue(group.color?.displayName ?? "Default")

        // macOS HIG: show both reorder actions when reordering is
        // possible, disable the inapplicable one at the edges. Hiding
        // would make the menu shape jitter across rows and break
        // muscle memory for which item is which.
        if !isFiltering, totalGroupCount > 1, let currentGroupIndex {
            Divider()

            Button("Move Group Up") {
                onMoveGroup(currentGroupIndex, currentGroupIndex - 1)
            }
            .disabled(currentGroupIndex == 0)

            Button("Move Group Down") {
                onMoveGroup(currentGroupIndex, currentGroupIndex + 1)
            }
            .disabled(currentGroupIndex == totalGroupCount - 1)
        }

        // Suppressed while filtering — the header reflects only the
        // matched subset, so a whole-group destructive action could
        // silently close hidden workspaces — and for unresolved or
        // stale rows (nil currentGroupIndex), where an ID-keyed
        // mutation could hit a different group than the one shown
        // (same gating rationale as Move Group above). No longer
        // disabled for the sole empty group: the store accepts
        // removing the last group, leaving the first-launch empty
        // state.
        if !isFiltering, currentGroupIndex != nil {
            Divider()

            Button(SidebarGroupClosePolicy.actionLabel, role: .destructive) {
                onCloseGroup()
            }
        }
    }
}
