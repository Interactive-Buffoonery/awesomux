import AwesoMuxCore
import DesignSystem
import SwiftUI

struct NewWorkspaceMenuButton: View, Equatable {
    let size: CGFloat
    let cornerRadius: CGFloat
    /// Resting background fill. Serves the collapsed rail and the expanded
    /// Agents header (the expanded Workspaces header uses
    /// `NewWorkspaceSplitButton`) — the rail passes
    /// `surface.elevated.opacity(0.6)` to match the search icon button
    /// stacked above it.
    let restFill: Color
    let menu: NewWorkspaceMenu
    /// Agents mode has no workspace context to infer a group from, so the
    /// menu asks for one instead of offering a default "New Workspace".
    var forAgents = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(restFill)
            AppDropdown(
                items: menu.items(for: forAgents ? .agents : .rail),
                menuTitle: forAgents ? String(localized: "New Agent menu") : Self.workspaceMenuLabel
            ) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: size, height: size)
                    .contentShape(Rectangle())
            }
            .frame(width: size, height: size)
            .foregroundStyle(Color.awesoMux.railText)
            .accessibilityLabel(
                forAgents
                    ? String(
                        localized: "New Agent menu", comment: "Accessibility label for the sidebar menu that creates an agent")
                    : Self.workspaceMenuLabel
            )
            .accessibilityHint(
                forAgents
                    ? String(
                        localized: "Choose a group for the new agent",
                        comment: "Accessibility hint for the sidebar menu that creates an agent")
                    : String(
                        localized: "Opens workspace creation options",
                        comment: "Accessibility hint for the sidebar menu that creates a workspace")
            )
            .help(
                forAgents
                    ? String(localized: "New Agent", comment: "Tooltip for the sidebar menu that creates an agent")
                    : Self.workspaceMenuLabel)
        }
        .frame(width: size, height: size)
    }

    private static let workspaceMenuLabel = String(
        localized: "New Workspace menu",
        comment: "Accessibility label and tooltip for the sidebar menu that creates a workspace")
}

@MainActor
struct NewWorkspaceMenu: Equatable {
    enum Placement { case rail, split, agents }

    let groups: [(id: SessionGroup.ID, name: String)]
    let onNewWorkspace: () -> Void
    let onNewWorkspaceInGroup: (SessionGroup.ID) -> Void
    let onNewWorkspaceGroup: () -> Void

    // Keep an open dropdown stable across unrelated sidebar updates.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.groups.elementsEqual(rhs.groups) { $0 == $1 }
    }

    func items(for placement: Placement) -> [AppDropdownItem] {
        let forAgents = placement == .agents
        let newGroup = AppDropdownItem(
            title: forAgents ? String(localized: "New Agent in New Group…") : String(localized: "New Workspace Group…"),
            action: onNewWorkspaceGroup)
        var items: [AppDropdownItem] = []
        if placement == .rail {
            items.append(AppDropdownItem(title: String(localized: "New Workspace"), action: onNewWorkspace))
        }
        if placement == .split { items.append(newGroup) }
        if !groups.isEmpty {
            items.append(.heading(forAgents ? String(localized: "New Agent in") : String(localized: "New Workspace in…")))
            items += groups.map { group in
                AppDropdownItem(title: group.name, id: group.id) { onNewWorkspaceInGroup(group.id) }
            }
        }
        if placement != .split { items.append(newGroup) }
        return items
    }
}
