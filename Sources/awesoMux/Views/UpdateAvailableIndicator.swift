import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct UpdateAvailableIndicator: View {
    let displayMode: SidebarWidthMode
    let onOpenAgentSettings: () -> Void

    @Environment(AgentPluginSettingsViewModel.self) private var agentPlugins

    @Environment(UpdateController.self) private var updateController
    @Environment(\.awAccent) private var accentResolver

    var body: some View {
        if agentPlugins.hasAvailableUpdate {
            let title = String(localized: "Plugin update available", comment: "Sidebar button to review status plugin updates")
            Button(action: onOpenAgentSettings) {
                label(title: title, icon: "puzzlepiece.extension")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityHint(String(localized: "Opens Agents settings", comment: "Status plugin update button hint"))
            .help(title)
            .padding(.horizontal, displayMode == .collapsed ? 10 : 12)
            .padding(.vertical, 6)
        }
        if let version = updateController.availableVersion {
            indicator(for: version)
        }
    }

    private func indicator(for version: String) -> some View {
        let accessibilityLabel = Self.accessibilityLabel(for: version)
        return AppDropdown(
            items: [
                AppDropdownItem(title: String(localized: "Update…", comment: "Menu action to start an available app update")) {
                    updateController.checkForUpdates()
                },
                AppDropdownItem(
                    title: String(localized: "Skip for Now", comment: "Menu action to dismiss the available app update for now")
                ) { updateController.skipAvailableUpdate() },
            ], menuTitle: accessibilityLabel
        ) {
            label(title: String(localized: "Update Available", comment: "Sidebar update reminder title"), icon: "arrow.down.circle")
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(String(localized: "Opens update options", comment: "Accessibility hint for the available app update menu"))
        .help(accessibilityLabel)
        .frame(
            width: displayMode == .collapsed ? 40 : nil,
            height: displayMode == .collapsed ? 40 : nil
        )
        .frame(
            minHeight: displayMode == .collapsed ? nil : 32
        )
        .frame(maxWidth: displayMode == .collapsed ? .infinity : nil, alignment: .center)
        .padding(.horizontal, displayMode == .collapsed ? 10 : 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func label(title: String, icon: String) -> some View {
        if displayMode == .collapsed {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
                .foregroundStyle(Self.foregroundColor(for: displayMode, accent: accentResolver.accent))
                .background(
                    Self.backgroundColor(for: displayMode, accent: accentResolver.accent),
                    in: RoundedRectangle(cornerRadius: AwRadius.panel)
                )
        } else {
            Label(title, systemImage: icon)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Self.foregroundColor(for: displayMode, accent: accentResolver.accent))
                .padding(.horizontal, 8)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
                .background(
                    Self.backgroundColor(for: displayMode, accent: accentResolver.accent),
                    in: RoundedRectangle(cornerRadius: AwRadius.pill)
                )
        }
    }

    static func accessibilityLabel(for version: String) -> String {
        String(
            localized: "Update available, version \(version)",
            comment: "Accessibility label for the sidebar update reminder; placeholder is the available version"
        )
    }

    static func foregroundColor(for displayMode: SidebarWidthMode, accent: AwAccent) -> Color {
        displayMode == .collapsed ? Color.awesoMux.accentOnChrome(accent) : Color.awesoMux.text
    }

    static func backgroundColor(for displayMode: SidebarWidthMode, accent: AwAccent) -> Color {
        displayMode == .collapsed
            ? Color.awesoMux.surface.elevated.opacity(0.6)
            : Color.awesoMux.accentSoft(accent)
    }
}
