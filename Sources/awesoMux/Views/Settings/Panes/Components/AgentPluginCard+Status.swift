import AwesoMuxConfig
import AppKit
import DesignSystem
import SwiftUI

struct AgentPluginWarningBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.awesoMux.peach)
                .accessibilityHidden(true)
            Text(message)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        // The triangle icon and peach tint carry the "caution" signal visually;
        // name the role so VoiceOver doesn't read it as ordinary body text.
        .accessibilityLabel(
            String(localized: "Warning: \(message)", comment: "Accessibility label for an agent plugin warning; argument is its message."))
    }
}

struct AgentPluginStatusBadge: View {
    let label: String
    let color: Color
    let accessibilityLabel: String
    let accessibilityHint: String

    init(label: String, color: Color, accessibilityLabel: String, accessibilityHint: String) {
        self.label = label
        self.color = color
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityHint = accessibilityHint
    }

    init(state: AgentPluginCardState) {
        self.init(
            label: state.statusLabel,
            color: Self.color(for: state.status),
            accessibilityLabel: String(
                localized: "\(state.title) status",
                comment: "Accessibility label for an agent plugin status badge; argument is the provider name."),
            accessibilityHint: state.statusDetail
        )
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(label)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.pill))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.pill)
                .stroke(Color.awesoMux.border, lineWidth: 0.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(label)
        .accessibilityHint(accessibilityHint)
    }

    static func color(for status: AgentPluginStatus) -> Color {
        switch status {
        case .notConfigured, .notInstalled, .disabled:
            Color.awesoMux.textFaint
        case .enabled:
            Color.awesoMux.green
        case .needsReview, .updateAvailable:
            Color.awesoMux.peach
        case .needsRepair, .unsupported:
            Color.awesoMux.red
        }
    }
}

extension AgentPluginConfirmation {
    var message: String {
        var lines = [
            String(
                localized: "Runs \(executablePath):",
                comment: "Agent plugin confirmation heading above the commands. The argument is the executable path.")
        ]
        lines.append(contentsOf: commandLines.map { "  \($0)" })
        if !configTargets.isEmpty {
            lines.append(
                String(
                    localized: "Affects: \(configTargets.joined(separator: ", "))",
                    comment: "Agent plugin confirmation line. The argument lists the affected configuration folders."))
        }
        return lines.joined(separator: "\n")
    }
}
