import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

private struct SidebarGroupHeaderHoverOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    /// Overrides pointer hover for deterministic hosted-view rendering tests.
    /// Production leaves this nil and continues to use live `onHover` state.
    var sidebarGroupHeaderHoverOverride: Bool? {
        get { self[SidebarGroupHeaderHoverOverrideKey.self] }
        set { self[SidebarGroupHeaderHoverOverrideKey.self] = newValue }
    }
}

/// Gate for the group header's close-group X (INT-739) — a hover reveal over
/// the count badge, except in an expanded empty group, where it rests visible.
///
/// Beyond that, the X carries the same guards as the context menu's
/// "Close Group" (see `groupContextMenuContent` for the rationale):
/// suppressed while filtering (the header reflects only the matched
/// subset, so closing would destroy hidden workspaces), and for unresolved
/// or stale rows (no resolved group index — an ID-keyed mutation could
/// hit a different group than the one shown). Every empty group gets the X,
/// including the last one: closing routes through `closeWorkspaceGroup`,
/// which skips the confirm dialog when there is no remote impact but still
/// confirms loss of an SSH creation default. This X is the sole pointer path
/// for every group: it rests
/// visible (no hover needed) in an expanded EMPTY group, and is a hover reveal
/// everywhere else.
///
/// `isCollapsed` (the group's own rows hidden — distinct from the
/// rail-collapsed `displayMode`, which suppresses the X entirely) keeps the
/// count badge, because a collapsed body makes the count the only signal of
/// what is inside.
struct SidebarGroupClosePolicy {
    static let actionLabel = String(
        localized: "Close Group",
        comment: "Label and help text for controls that close a workspace group."
    )

    /// This decides both visibility and hit-testing — `SidebarGroupHeaderRow`
    /// drives them from this one value. The native outline handles a double-click
    /// that spans two different headers when the first group disappears.
    ///
    /// Visibility inputs
    ///   - isHeaderHovered: pointer is over the header row. Reveals the X
    ///     everywhere except the expanded empty group, where it already rests
    ///     visible.
    ///   - displayMode: sidebar width mode; the collapsed rail renders no
    ///     count badge, so there is no slot to morph.
    ///   - isFiltering: the header reflects only the matched subset while
    ///     filtering, so a whole-group close could destroy hidden rows.
    ///   - hasResolvedGroupIndex: false for unresolved/stale rows, where an
    ///     ID-keyed mutation could hit a different group than shown.
    ///   - isGroupEmpty: the model's `group.sessions` emptiness (not the
    ///     filtered projection).
    ///   - isGroupCollapsed: the group's own rows are hidden. An expanded
    ///     empty group shows its emptiness directly, so the count badge is
    ///     redundant there and the X rests in that slot instead of waiting
    ///     for hover.
    ///   - isDragActive: any sidebar drag is in flight. Suppresses the resting
    ///     X — a drag is aiming at drop targets, and a destructive control
    ///     sitting in the flight path is the wrong thing to leave lit. The
    ///     hover half needs no term here: the row zeroes its hover flag when a
    ///     drag starts (tracking-area exits stop being delivered mid-drag).
    let isHeaderHovered: Bool
    let displayMode: SidebarWidthMode
    let isFiltering: Bool
    let hasResolvedGroupIndex: Bool
    let isGroupEmpty: Bool
    let isGroupCollapsed: Bool
    let isDragActive: Bool

    var showsCloseButton: Bool {
        // An expanded empty group has a visibly empty body, so "0" tells the
        // user nothing they cannot already see, and the X is the only thing
        // that slot can usefully hold. Collapsed, the body is hidden and the
        // count IS the only signal of what is in there, so it keeps the slot
        // and the X stays a hover reveal. A live drag suppresses the resting
        // half outright — the empty group's body is itself a drop target, and
        // the pointer is on its way there.
        let restsVisible = isGroupEmpty && !isGroupCollapsed && !isDragActive
        return (isHeaderHovered || restsVisible)
            && displayMode != .collapsed
            && !isFiltering
            && hasResolvedGroupIndex
    }
}

/// The group header row, extracted from `SidebarGroupView` so that its hover
/// state (`isHeaderHovered`, which drives the count-badge → close-X morph)
/// invalidates ONLY this subview. As `@State` on the parent it re-evaluated the
/// whole group body — including every `SidebarSessionTile` in the list — on each
/// pointer enter/exit (the known sidebar re-render-storm shape).
struct SidebarGroupHeaderRow: View {
    let group: SessionGroup
    let entries: [SidebarSessionEntry]
    let density: SidebarDensity
    let tint: ProjectTint
    let isCollapsed: Bool
    let isFiltering: Bool
    let displayMode: SidebarWidthMode
    let selectedSessionID: TerminalSession.ID?
    let displayedTitles: [TerminalSession.ID: String]
    let currentGroupIndex: Int?
    let totalGroupCount: Int
    /// `activeDragKind != nil` from the parent — any in-flight drag. Drags
    /// suppress tracking-area exits, so hover must be reset when one starts.
    let isDragActive: Bool
    let onToggle: () -> Void
    let onNewSessionInGroup: () -> Void
    let onConnectViaSSH: (SessionGroup) -> Void
    let onNewGroup: () -> Void
    let onRenameGroup: () -> Void
    let onSetGroupColor: (WorkspaceGroupColor?) -> Void
    let onCloseGroup: () -> Void
    let onMoveGroup: (Int, Int) -> Void
    let onGroupDragStarted: (SessionGroup.ID) -> UUID
    let focusedRowTarget: FocusState<SidebarVisibleRowTarget?>.Binding
    @Binding var isKeyboardNavigating: Bool

    @State var isHeaderHovered = false
    /// The close X's own focus, kept separate from `focusedRowTarget`: the X is
    /// not one of the sidebar's arrow-key rows, so it never appears in that
    /// enum and `isKeyboardNavigating` never describes it.
    @FocusState var isCloseButtonFocused: Bool
    @State var isPeekVisible = false
    @State private var peekTask: Task<Void, Never>?
    /// This header's box in the sidebar pane's `.global` space — handed to
    /// `SidebarPeekModel` so `ContentView` can draw the peek card aligned
    /// with the header, above the split. Mirrors `SidebarSessionTile.tileFrame`.
    @State var headerFrame: CGRect = .zero
    @Environment(\.isNativeSidebarRow) var isNativeSidebarRow
    @Environment(SidebarNativeDragActivity.self) private var nativeDragActivity: SidebarNativeDragActivity?
    var effectiveDragActive: Bool { isDragActive || nativeDragActivity?.kind != nil }
    @Environment(SidebarPeekModel.self) var peekModel
    @Environment(AppSettingsStore.self) var appSettingsStore
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.sidebarGroupHeaderHoverOverride) private var headerHoverOverride
    // Mirror the count badge's scaling: it renders with `.awFont(.Mono.meta)`,
    // whose point size is `@ScaledMetric(relativeTo: .subheadline)` off
    // `spec(.meta).baseSize` times the user `\.awTextScale` factor. Reproducing
    // both inputs here lets the close-X glyph and hit frame track the count text
    // instead of staying frozen at 9pt while a scaled count grows past it
    // (INT-237). At 100% both factors are 1.0, so the X renders byte-identically.
    @ScaledMetric(relativeTo: .subheadline)
    private var metaFontSize: CGFloat = AwFont.spec(AwFont.Mono.meta).baseSize
    @Environment(\.awTextScale) private var textScale

    var sessions: [TerminalSession] {
        entries.map(\.session)
    }

    var displayedTitleKey: [String?] {
        sessions.map { displayedTitles[$0.id] }
    }

    var executionPresentation: SessionGroupExecutionPresentation {
        SessionGroupExecutionPresentation(
            summary: executionSummary
        )
    }

    var executionSummary: SessionGroupExecutionSummary {
        SessionGroupExecutionSummary(group: group)
    }

    /// Only the collapsed rail's header shows the group roster — the
    /// expanded header already lists every workspace inline, and hovering
    /// an individual tile keeps showing the existing single-session peek
    /// (mutually exclusive by construction: this trigger and the tile's
    /// trigger call different `SidebarPeekModel` methods).
    var canPeek: Bool {
        displayMode == .collapsed
    }

    func updatePeekVisibility() {
        guard canPeek,
            isHeaderHovered || (focusedRowTarget.wrappedValue == .group(group.id) && isKeyboardNavigating)
        else {
            cancelPeek()
            return
        }
        guard !isPeekVisible else { return }

        peekTask?.cancel()
        peekTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            isPeekVisible = true
        }
    }

    func cancelPeek() {
        peekTask?.cancel()
        peekTask = nil
        guard isPeekVisible else { return }
        isPeekVisible = false
    }

    func refreshPeek() {
        peekModel.refreshGroup(
            group: group,
            tint: tint,
            sessions: sessions,
            activeSessionID: selectedSessionID,
            titles: displayedTitles
        )
    }

    /// The count text's scale relative to its 100% size, so the close-X can
    /// multiply its base 9pt glyph / 20pt frame and stay proportional.
    var textScaleFactor: CGFloat {
        (metaFontSize / AwFont.spec(AwFont.Mono.meta).baseSize) * CGFloat(AwTextScale.clamp(textScale))
    }

    /// Live pointer presence over the header, or the test override standing in
    /// for it. Feeds the close policy's hover term; an expanded empty group
    /// rests its X without this, and the peek lifecycle owns the resets.
    private var isPointerOverHeader: Bool {
        headerHoverOverride ?? isHeaderHovered
    }

    /// The close-group X takes the count badge's slot in the expanded header —
    /// resting there for an empty group, on hover otherwise; the collapsed
    /// rail renders no badge, so no X (INT-739). Gate logic lives in
    /// `SidebarGroupClosePolicy` so its truth table is unit-testable.
    var showsGroupCloseButton: Bool {
        SidebarGroupClosePolicy(
            isHeaderHovered: isPointerOverHeader,
            displayMode: displayMode,
            isFiltering: isFiltering,
            hasResolvedGroupIndex: currentGroupIndex != nil,
            // Reads the model's `group.sessions` (like the context menu's
            // disabled check), not the projected `entries` the count badge
            // renders. The projection also floats pinned sessions out of their
            // group with no filter active (`SidebarPinnedProjection.apply`), so
            // `entries` can be empty for a group that still holds workspaces —
            // exactly the direction that would rest a close X over a group the
            // store then refuses to remove.
            isGroupEmpty: group.sessions.isEmpty,
            isGroupCollapsed: isCollapsed,
            isDragActive: effectiveDragActive
        ).showsCloseButton
    }
}
