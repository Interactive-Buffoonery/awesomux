import DesignSystem
import SwiftUI

struct NewWorkspaceSplitButton: View, Equatable {
    let restFill: Color
    let menu: NewWorkspaceMenu
    let primaryFocusRequestID: Int
    let primaryFocusIsActive: Bool

    private let primarySize: CGFloat = AwSpacing.searchFieldHeight
    private let cornerRadius: CGFloat = 7
    /// Reserve a 24 pt target for the expanded row's menu (WCAG 2.5.8).
    private let chevronWidth: CGFloat = 24
    /// A double-click on the primary button should create only one workspace.
    private let doubleClickGuardInterval: Duration = .milliseconds(400)

    @State private var isPrimaryHovering = false
    @State private var isChevronHovering = false
    @State private var lastCreateAt: ContinuousClock.Instant?

    // Keep presentation stable during unrelated sidebar activity updates.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.restFill == rhs.restFill
            && lhs.menu == rhs.menu
            && lhs.primaryFocusRequestID == rhs.primaryFocusRequestID
            && lhs.primaryFocusIsActive == rhs.primaryFocusIsActive
    }

    var body: some View {
        HStack(spacing: 0) {
            primaryButton
            Rectangle()
                .fill(Color.awesoMux.border2)
                .frame(width: 0.5, height: primarySize * 0.6)
                // Purely decorative — without this, VoiceOver announces an
                // unlabeled element between "New Workspace" and "New
                // Workspace Options".
                .accessibilityHidden(true)
            chevronButton
        }
        .background(restFill, in: RoundedRectangle(cornerRadius: cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
    }

    private var primaryButton: some View {
        // Size both hover fills independently of the controls so a label
        // that hugs its glyph still highlights the entire segment.
        ZStack {
            // Square inner corners keep the hover fill flush against the divider.
            UnevenRoundedRectangle(
                topLeadingRadius: cornerRadius - 2,
                bottomLeadingRadius: cornerRadius - 2,
                bottomTrailingRadius: 0,
                topTrailingRadius: 0
            )
            .fill(isPrimaryHovering ? Color.awesoMux.surface.hover : Color.clear)
            .accessibilityHidden(true)
            primaryAction
        }
        .frame(width: primarySize, height: primarySize)
        .onHover { isPrimaryHovering = $0 }
        // SwiftUI can remove either segment without sending a final hover exit.
        .onDisappear { isPrimaryHovering = false }
        .help("New Workspace")
    }

    private var primaryAction: some View {
        Button(action: guardedNewWorkspace) {
            Image(systemName: "plus")
                // Match the search icon's weight. Heavier glyphs look brighter
                // even with the same foreground color.
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.awesoMux.railText)
                .frame(width: primarySize, height: primarySize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityHidden(true)
        .overlay {
            SidebarNewWorkspaceFocusTarget(
                focusRequestID: primaryFocusRequestID,
                focusIsActive: primaryFocusIsActive,
                onActivate: guardedNewWorkspace
            )
            .frame(width: primarySize, height: primarySize)
            .allowsHitTesting(false)
        }
    }

    private var chevronButton: some View {
        ZStack {
            // Square inner corners keep the hover fill flush against the divider.
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: cornerRadius - 2,
                topTrailingRadius: cornerRadius - 2
            )
            .fill(isChevronHovering ? Color.awesoMux.surface.hover : Color.clear)
            AppDropdown(items: menu.items(for: .split), menuTitle: String(localized: "New Workspace Options")) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .medium))
                    .frame(width: chevronWidth, height: primarySize)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(Color.awesoMux.railText)
        }
        .frame(width: chevronWidth, height: primarySize)
        .onHover { isChevronHovering = $0 }
        .onDisappear { isChevronHovering = false }
        .accessibilityLabel("New Workspace Options")
        .accessibilityHint("Opens a menu to create a new workspace group or a workspace in a specific group.")
        .help("New Workspace Options")
    }

    private func guardedNewWorkspace() {
        let now = ContinuousClock.now
        // A backward wall-clock adjustment could block new clicks until
        // the clock caught up with the previous click.
        if let lastCreateAt, now - lastCreateAt < doubleClickGuardInterval {
            return
        }
        lastCreateAt = now
        menu.onNewWorkspace()
    }
}
