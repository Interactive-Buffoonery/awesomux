import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension SidebarGroupHeaderRow {

    var body: some View {
        let isHighContrast = contrast == .increased
        let groupTintMarkerSize: CGFloat = isHighContrast ? 8 : 6

        // Split at the peek-lifecycle modifiers (`withPeekLifecycle`) so the
        // type-checker sees two expressions instead of one — the combined
        // chain (gestures + focus + drag + peek onChange×7 + accessibility)
        // times out, the same failure mode `groupContextMenuContent`'s own
        // extraction comment describes for the menu content.
        let chrome = groupHeader(
            isHighContrast: isHighContrast,
            groupTintMarkerSize: groupTintMarkerSize
        )
        .padding(.horizontal, displayMode == .collapsed ? 0 : 4)
        .padding(.bottom, density.groupHeaderBottomPadding)
        // The row must be at least as tall as the pointer target it hosts.
        // The close X is a trailing OVERLAY, and an overlay does not contribute
        // to its parent's size — so the row sized itself from its text (17pt
        // comfortable, 15pt compact) and the 24pt X hung off both edges. The
        // top of that overflow is clipped by the sidebar's `ScrollView`, which
        // took the focus ring's top stroke AND the top of the tappable area
        // with it: the 24x24 minimum was declared but not delivered.
        //
        // Scaled by `textScaleFactor` for the same reason the target is — the
        // floor has to track the target, or a large text setting reintroduces
        // the overflow at a bigger size.
        .frame(
            maxWidth: .infinity,
            minHeight: Self.closeTargetBaseSize * textScaleFactor,
            alignment: .leading
        )
        .contentShape(Rectangle())
        // `.simultaneousGesture(TapGesture)` instead of `.onTapGesture`
        // — the latter is gesture-exclusive on macOS and blocks
        // `.onDrag` from activating. `.simultaneousGesture` composes
        // with the drag so both can fire (tap on quick click, drag
        // on hold + motion).
        .simultaneousGesture(
            TapGesture().onEnded {
                isKeyboardNavigating = false
                onToggle()
            }
        )
        // Deliberately NOT the session row's vacate-on-tap treatment
        // (INT-652): a header click toggles collapse without changing the
        // selection, so no surface mounts and nothing would reclaim a
        // vacated responder. Parking focus on the header (click-to-focus)
        // keeps sidebar arrow-key navigation alive after a collapse, and
        // also retargets focus off any row the collapse just hid.
        .focusable()
        .focused(focusedRowTarget, equals: .group(group.id))
        // Suppress the macOS system focus ring; the accent `awFocusRing`
        // below is our keyboard-only focus indicator (see session row).
        .focusEffectDisabled()
        .awFocusRing(
            focusedRowTarget.wrappedValue == .group(group.id) && isKeyboardNavigating,
            cornerRadius: 6
        )
        .sidebarDrag(enabled: !isNativeSidebarRow) {
            let dragID = onGroupDragStarted(group.id)
            let provider = NSItemProvider()
            registerSidebarDragPayload(
                WorkspaceGroupDragItem(groupID: group.id, dragID: dragID),
                on: provider
            )
            return provider
        } preview: {
            SidebarGroupDragPreview(
                name: group.name,
                count: sessions.count,
                tint: tint.hue
            )
        }
        // Sibling overlay, not a child of the header HStack — mirrors the
        // session tile's close button (SidebarSessionTile) so the Button's
        // click never reaches the header's simultaneous collapse-toggle
        // TapGesture. Order is load-bearing: this must stay AFTER
        // .simultaneousGesture and .onDrag, or the parent tap fires too.
        .overlay(alignment: .trailing) { groupCloseButton }
        .background {
            if canPeek {
                SidebarRowGeometry { headerFrame = $0 }
            }
        }
        // .onHover must sit ABOVE the overlay (mirrors the session tile's
        // order), so the X counts as part of the hovered region. Attached
        // below it, the hover-gated hittable X occludes the header, which
        // reads as a pointer EXIT → gate flips → X unhittable → re-enter →
        // … an X/count oscillation as the pointer nears the badge.
        .onHover { hovering in
            isHeaderHovered = hovering
            // Moving the pointer over the header is a pointer-modality
            // signal, so hide the keyboard focus ring.
            if hovering {
                isKeyboardNavigating = false
            }
            updatePeekVisibility()
        }

        return withPeekLifecycle(chrome)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            // Default activation for VoiceOver (VO+space). Refactoring
            // off `Button` to free `.onDrag` removed the built-in
            // button activation — restoring it explicitly so the
            // announced `.isButton` trait actually does something.
            .accessibilityAction { onToggle() }
            .accessibilityLabel(
                {
                    // Include color tint in the label so VoiceOver users hear the
                    // currently-assigned color — the visual 6×6 dot is otherwise
                    // the only signal that a user-chosen tint actually applied.
                    let colorSuffix = group.color.map { ", \($0.displayName) tint" } ?? ""
                    let location = executionPresentation.accessibilityText
                    if sessions.isEmpty {
                        return "\(group.name), empty workspace group, \(location)\(colorSuffix)"
                    }
                    return
                        "\(group.name), \(LocalizedPluralStrings.sidebarGroupWorkspaces(count: sessions.count)), \(location)\(colorSuffix)"
                }()
            )
            .accessibilityValue(groupAccessibilityValue)
            .accessibilityAddTraits(.isHeader)
            .accessibilityAddTraits(
                sessions.contains(where: { $0.id == selectedSessionID }) ? [.isSelected] : []
            )
            .contextMenu { groupContextMenuContent }
            .accessibilityActions { groupAccessibilityActionsContent }
    }

    /// The group-roster peek's full hover/keyboard/drag/filter lifecycle,
    /// extracted out of `body`'s modifier chain for the same type-checking
    /// reason `groupContextMenuContent` was extracted (see its comment) —
    /// this many `.onChange` handlers plus everything else in `body` is too
    /// much for one expression.
    @ViewBuilder
    private func withPeekLifecycle(_ content: some View) -> some View {
        content
            // mouseExited isn't delivered when the header is torn out from
            // under a stationary pointer (filter removes the group, structural
            // rebuild) — same reset the session tile carries. Without it a
            // stale-true flag both reveals AND arms the X on reappear with no
            // live hover. The resting X (expanded empty group) is revealed
            // regardless, but this reset still governs whether it can be
            // clicked, which is the half that destroys a group.
            .onDisappear {
                isHeaderHovered = false
                cancelPeek()
                peekModel.hideGroup(for: group.id)
            }
            // Dragging suppresses tracking-area exits. Clear hover so the
            // close button cannot stay armed when the group moves.
            .onChange(of: effectiveDragActive) { _, active in
                if active {
                    isHeaderHovered = false
                    cancelPeek()
                }
            }
            // Clearing the filter by keyboard can reveal a close button
            // beneath a stationary pointer. Require fresh hover to arm it.
            .onChange(of: isFiltering) { _, _ in
                isHeaderHovered = false
                cancelPeek()
            }
            .onChange(of: isPeekVisible) { _, visible in
                setPeekVisible(visible)
            }
            .onChange(of: headerFrame) { _, frame in
                peekModel.updateGroupFrame(
                    for: group.id,
                    frame: frame,
                    position: appSettingsStore.appearance.value.sidebarPosition
                )
            }
            // Keyed on `peekRefreshKey` (not just `entries`' plain equality) so
            // a per-session state change entries' `==` excludes (e.g. a shell
            // idle↔busy flip) still refreshes a live card — same reasoning as
            // the single-session tile's `peekRefreshKey` onChange. This array
            // is a strict superset of what an `entries`-keyed onChange would
            // catch: any add/remove/reorder also changes this array's length
            // or order.
            .onChange(of: sessions.map(\.peekRefreshKey)) { _, _ in
                refreshPeek()
            }
            // Keyed on the group VALUE, not just the derived signals below.
            // The card reads `group.name` and `group.sessions` directly, and
            // neither has its own trigger: a rename fires nothing, and an empty
            // group gaining its first (immediately pinned) session only fires
            // `executionSummary` by the accident that pane count crosses zero.
            // Relying on that coupling means a change to how the summary counts
            // panes silently staled the card.
            .onChange(of: group) { _, _ in
                refreshPeek()
            }
            .onChange(of: executionSummary) { _, _ in
                refreshPeek()
            }
            // The roster's active-row highlight is derived from
            // `selectedSessionID`, which can change without touching this
            // group's own `entries` (e.g. selecting a session in a different
            // group) — without this the highlight goes stale on a live card.
            .onChange(of: selectedSessionID) { _, _ in
                refreshPeek()
            }
            .onChange(of: displayedTitleKey) { _, _ in
                // A publishing store mutation can advance the coarse snapshot
                // without changing the already-captured session values.
                refreshPeek()
            }
            .onChange(of: displayMode) { _, _ in
                // Re-evaluate on a ⌘\ toggle even when the pointer never moves
                // — expanding the rail must dismiss a showing group peek
                // (`canPeek` gates it off), matching the tile's own
                // displayMode re-check.
                updatePeekVisibility()
            }
            .onChange(of: focusedRowTarget.wrappedValue) { _, _ in
                updatePeekVisibility()
            }
    }

    private func setPeekVisible(_ visible: Bool) {
        if visible {
            peekModel.showGroup(
                group: group,
                tint: tint,
                sessions: sessions,
                activeSessionID: selectedSessionID,
                titles: displayedTitles,
                frame: headerFrame,
                position: appSettingsStore.appearance.value.sidebarPosition
            )
        } else if canPeek {
            // Always hittable (every row jumps), so always request the
            // graced hide — never the immediate one — matching the
            // multi-pane tile's card, not the single-pane summary path.
            peekModel.requestHideGroup(for: group.id)
        } else {
            // The rail itself stopped being collapsed — there's no gap
            // left for the pointer to be reaching across, so the grace
            // (which exists to survive that gap) doesn't apply here. An
            // immediate hide prevents the card from stranding open if the
            // pointer happens to be resting on it when displayMode changes.
            peekModel.hideGroup(for: group.id)
        }
    }
}
