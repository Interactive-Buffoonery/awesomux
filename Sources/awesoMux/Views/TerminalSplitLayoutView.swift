import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct TerminalSplitLayoutView: View {
    let session: TerminalSession
    let split: TerminalSplit
    let sessionStore: SessionStore
    let runtime: GhosttyRuntime
    let dragCoordinator: PaneDragCoordinator
    let suppressTopFocusAccentForActivePane: Bool
    // See TerminalPaneLayoutView.abutsWindowTop (#82).
    var abutsWindowTop: Bool = false
    private struct PrimaryDrag {
        let token: UUID
        let mount: PrimaryPaneTree.Mount
        let splitID: TerminalSplit.ID
        let startFraction: Double
        var fraction: Double
    }

    @Environment(\.primaryPaneTreeContext) private var primaryContext
    @State private var primaryDrag: PrimaryDrag?
    @State private var dragStartFraction: Double?
    @State private var dragFraction: Double?
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let fraction = displayedFraction

            // When the active pane sits directly below a horizontal-split
            // divider, the divider absorbs the focus highlight — one line,
            // not a grey divider stacked with the pane's top accent. The
            // suppression flag and the divider focus state MUST share this
            // predicate. `isSinglePane` clamps to the leaf case so ancestor
            // dividers in nested splits don't also light up.
            //
            // Other configurations (`.first`-active, or any vertical split)
            // have no adjacency between the pane's top accent and the
            // divider — no absorption needed; the top accent stands alone.
            //
            // `.needs` is the exception: the divider can't carry the thicker,
            // glowing escalation (and goes neutral under Increase Contrast), so
            // letting it absorb a needs rail would hide the attention cue for a
            // bottom-of-horizontal-split pane. Keep the loud rail on the pane.
            // Keyed on the active pane's OWN `focusAccentAwState(for:)` (not the
            // session fold) so only that pane's unacknowledged attention blocks
            // the absorb — a needy sibling elsewhere paints its own rail instead.
            let activePaneAccentState = session.focusAccentAwState(
                forPaneID: session.activePaneID
            )
            let dividerAbsorbsTopAccent =
                split.orientation == .horizontal
                && split.second.isSinglePane
                && split.second.visiblePaneIDs.contains(session.activePaneID)
                && activePaneAccentState != .needs
            // The absorbed rail carries the active pane's state (absorb requires
            // it to be non-`.needs`, so this never paints the escalation hue).
            let dividerFocusState: AwState? =
                dividerAbsorbsTopAccent ? activePaneAccentState : nil

            switch split.orientation {
            case .vertical:
                let isStacked = stacksTabGroup(at: size.width)
                // One container for both arrangements keeps pane identity, so
                // resizing the window cannot discard an unsent document draft.
                let arrangement = isStacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                let length = isStacked ? size.height : size.width
                let firstLength = max(0, length * fraction - SplitDivider.layoutThickness / 2)
                let secondLength = max(0, length * (1 - fraction) - SplitDivider.layoutThickness / 2)
                arrangement {
                    firstLayout
                        .frame(width: isStacked ? nil : firstLength, height: isStacked ? firstLength : nil)

                    if isStacked {
                        Rectangle()
                            .fill(Color.awesoMux.border2)
                            .frame(height: SplitDivider.layoutThickness)
                            .accessibilityHidden(true)
                    } else {
                        verticalDividerColumn(size: size)
                            .zIndex(dividerZIndex)
                    }

                    layoutView(split.second, abutsWindowTop: abutsWindowTop && !isStacked)
                        .frame(width: isStacked ? nil : secondLength, height: isStacked ? secondLength : nil)
                }

            case .horizontal:
                VStack(spacing: 0) {
                    firstLayout
                        .frame(height: max(0, size.height * fraction - SplitDivider.layoutThickness / 2))

                    divider(availableLength: size.height, focusAccentState: dividerFocusState)
                        .zIndex(dividerZIndex)

                    layoutView(
                        split.second,
                        suppressTopFocusAccentForActivePane: dividerAbsorbsTopAccent,
                        abutsWindowTop: false
                    )
                    .frame(height: max(0, size.height * (1 - fraction) - SplitDivider.layoutThickness / 2))
                }
            }
        }
        .onChange(of: split.id) { _, _ in
            resetDrag()
        }
    }

    /// Depends on the available width, not the divider position: the stacked
    /// arrangement has no divider to drag back.
    private func stacksTabGroup(at width: CGFloat) -> Bool {
        guard width < 600 else { return false }
        return [split.first, split.second].contains { layout in
            if case let .documentGroup(group) = layout { return !group.isBrowserOnly }
            return false
        }
    }

    private var firstLayout: some View {
        layoutView(split.first)
    }

    /// A vertical divider in the top row gets a chrome cap the height of the
    /// pane focus band, carrying the same top-aligned tab-edge line — so the
    /// divider terminates at the tab edge instead of poking toward the
    /// titlebar (the hairline that used to terminate it is gone, #82), and
    /// the edge line reads as one continuous stroke across panes and divider.
    @ViewBuilder
    private func verticalDividerColumn(size: CGSize) -> some View {
        let divider = divider(availableLength: size.width, focusAccentState: nil)
        if abutsWindowTop {
            VStack(spacing: 0) {
                // Continue the tab-edge line across the divider column; the
                // divider band rises to meet it. (A band-height chrome cap was
                // tried first and left a dark notch at the top of every
                // top-row divider once the edge line moved to the top of the
                // band — the divider itself is the right filler below the
                // line, #82.)
                Rectangle()
                    .fill(Color.awesoMux.border2)
                    .frame(width: SplitDivider.layoutThickness, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                divider
            }
        } else {
            divider
        }
    }

    private func layoutView(
        _ layout: TerminalPaneLayout,
        suppressTopFocusAccentForActivePane: Bool? = nil,
        abutsWindowTop: Bool? = nil
    ) -> some View {
        TerminalPaneLayoutView(
            session: session,
            layout: layout,
            sessionStore: sessionStore,
            runtime: runtime,
            dragCoordinator: dragCoordinator,
            suppressTopFocusAccentForActivePane: suppressTopFocusAccentForActivePane
                ?? self.suppressTopFocusAccentForActivePane,
            abutsWindowTop: abutsWindowTop ?? self.abutsWindowTop
        )
    }

    // Keep the AppKit grab area (which extends past the one-point footprint)
    // in front of both adjacent panes for hit testing.
    private var dividerZIndex: Double { primaryContext == nil ? 0 : 1 }

    private var displayedFraction: Double {
        if let primaryContext, let primaryDrag, primaryDrag.splitID == split.id,
            primaryContext.currentMount == primaryDrag.mount,
            primaryContext.tree.ownsDrag(primaryDrag.token, splitID: split.id, mount: primaryDrag.mount)
        {
            return primaryDrag.fraction
        }
        return dragFraction ?? split.firstFraction
    }

    private func divider(availableLength: CGFloat, focusAccentState: AwState?) -> some View {
        let primaryInput = primaryContext.map { context in
            let mount = context.currentMount
            return PrimarySplitDividerInput(
                mount: mount,
                splitID: split.id,
                begin: { token in
                    beginPrimaryDrag(token, mount: mount, context: context, availableLength: availableLength)
                },
                change: { token, translation in
                    changePrimaryDrag(token, translation: translation, availableLength: availableLength, context: context)
                },
                end: { token, commit in
                    endPrimaryDrag(token, commit: commit, mount: mount, context: context)
                }
            )
        }
        return SplitDivider(
            orientation: split.orientation,
            currentFraction: displayedFraction,
            focusAccentState: focusAccentState,
            primaryInput: primaryInput
        ) { translation in
            resize(using: split.orientation == .vertical ? translation.width : translation.height, availableLength: availableLength)
        } onEnded: {
            commitResize()
        } onAdjust: { delta in
            sessionStore.resizeSplit(
                id: split.id,
                firstFraction: split.firstFraction + delta,
                in: session.id
            )
        }
    }

    private func beginPrimaryDrag(
        _ token: UUID, mount: PrimaryPaneTree.Mount?, context: PrimaryPaneTreeContext, availableLength: CGFloat
    ) -> Bool {
        guard availableLength.isFinite, availableLength > SplitDivider.layoutThickness,
            let mount, context.currentMount == mount,
            let currentSplit = sessionStore.session(id: session.id)?.layout.split(id: split.id),
            currentSplit.orientation == split.orientation,
            context.tree.beginDrag(token, splitID: split.id, mount: mount)
        else { return false }
        primaryDrag = PrimaryDrag(
            token: token, mount: mount, splitID: split.id,
            startFraction: currentSplit.firstFraction, fraction: currentSplit.firstFraction
        )
        return true
    }

    private func changePrimaryDrag(
        _ token: UUID, translation: CGSize, availableLength: CGFloat, context: PrimaryPaneTreeContext
    ) -> Bool {
        guard var drag = primaryDrag, drag.token == token else { return false }
        let distance = split.orientation == .vertical ? translation.width : translation.height
        guard availableLength.isFinite, availableLength > SplitDivider.layoutThickness,
            context.currentMount == drag.mount,
            context.tree.ownsDrag(token, splitID: split.id, mount: drag.mount),
            sessionStore.session(id: session.id)?.layout.split(id: split.id)?.orientation == split.orientation
        else { return false }
        drag.fraction = (drag.startFraction + Double(distance / availableLength)).clampedSplitFraction
        primaryDrag = drag
        return true
    }

    private func endPrimaryDrag(
        _ token: UUID, commit: Bool, mount: PrimaryPaneTree.Mount?, context: PrimaryPaneTreeContext
    ) {
        guard let mount else { return }
        defer { context.tree.endDrag(token, splitID: split.id, mount: mount) }
        guard let drag = primaryDrag, drag.token == token, drag.mount == mount, drag.splitID == split.id else { return }
        if commit, context.currentMount == drag.mount,
            context.tree.ownsDrag(token, splitID: split.id, mount: drag.mount),
            let currentSplit = sessionStore.session(id: session.id)?.layout.split(id: split.id),
            currentSplit.orientation == split.orientation, currentSplit.firstFraction != drag.fraction
        {
            sessionStore.resizeSplit(id: split.id, firstFraction: drag.fraction, in: session.id)
        }
        primaryDrag = nil
    }

    private func resize(using translation: CGFloat, availableLength: CGFloat) {
        guard availableLength > SplitDivider.layoutThickness else {
            resetDrag()
            return
        }

        if translation == 0 || dragStartFraction == nil {
            dragStartFraction = split.firstFraction
        }

        let startFraction = dragStartFraction ?? split.firstFraction
        let nextFraction = startFraction + Double(translation / availableLength)
        dragFraction = nextFraction.clampedSplitFraction
    }

    private func commitResize() {
        if let dragFraction {
            sessionStore.resizeSplit(
                id: split.id,
                firstFraction: dragFraction,
                in: session.id
            )
        }

        resetDrag()
    }

    private func resetDrag() {
        dragStartFraction = nil
        dragFraction = nil
    }
}
