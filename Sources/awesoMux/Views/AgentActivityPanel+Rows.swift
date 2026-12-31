import AwesoMuxCore
import DesignSystem
import SwiftUI

extension AgentActivityPanel {
    // No activity age: the pane's freshness timestamp advances on heartbeats, so
    // it would not mean "last real activity".
    func row(_ item: AgentActivityPanelItem, available: Bool, active: Bool) -> some View {
        let detail =
            !available
            ? String(localized: "Pane closed", comment: "A held agent row whose pane has closed")
            : !active
                ? String(localized: "Agent no longer active", comment: "A held row whose terminal is no longer running an agent")
                : item.row.detail
        let selected = selectedPaneID == item.id
        let highContrast = contrast == .increased
        let groupColor = item.groupAccent.map { Color.awesoMux.sidebarTintText($0) } ?? Color.awesoMux.railText
        let borderColor = rowBorderColor(item, available: available, active: active, selected: selected)
        let unread = available && active && item.row.unread > 0
        let a11yLabel = rowLabel(item, active: active && available, unread: unread, detail: detail)
        let hasReminder =
            item.row.attentionReason?.awaitsExplicitAnswer != true && (item.row.attentionReason != nil || item.row.hasUnansweredTurn)
        let controls = pullRequestControls?(item.row)
        let canShowActions = available && (hasReminder || controls != nil)
        return VStack(alignment: .leading, spacing: 4) {
            rowHeader(item, groupColor: groupColor, controls: controls)
            navigationButton(item, groupColor: groupColor, available: available, canShowActions: canShowActions, a11yLabel: a11yLabel)
            rowStatus(item, available: available, active: active, detail: detail, unread: unread)
        }
        .disabled(!available)
        .padding(8)
        .overlay {
            AgentCardSecondaryClick { if canShowActions { menuPaneID = item.id } }
                .allowsHitTesting(canShowActions)
        }
        .accessibilityActions {
            if canShowActions {
                Button(String(localized: "Agent actions")) { menuPaneID = item.id }
            }
        }
        .background {
            rowMenu(item, canShowActions: canShowActions, controls: controls, hasReminder: hasReminder)
        }
        .background(
            selected ? Color.awesoMux.text.opacity(0.04) : Color.clear, in: RoundedRectangle(cornerRadius: AwRadius.panel)
        )
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.panel)
                .strokeBorder(
                    borderColor,
                    style: StrokeStyle(
                        lineWidth: selected ? (highContrast ? 2 : 1.5) : (highContrast ? 1 : 0.5)
                    )
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func rowBorderColor(_ item: AgentActivityPanelItem, available: Bool, active: Bool, selected: Bool) -> Color {
        let needsAttention = available && active && item.row.section == .needsYou
        let highContrast = contrast == .increased
        if selected {
            return highContrast && !tintedHighContrast ? .awesoMux.dividerHoverHC : .awesoMux.accentOnChrome(accentResolver.accent)
        }
        if needsAttention { return item.row.state.awState.color }
        return highContrast ? .awesoMux.dividerRestHC : .awesoMux.border
    }

    private func rowLabel(_ item: AgentActivityPanelItem, active: Bool, unread: Bool, detail: String) -> String {
        let finished = active && item.row.section == .finished && item.row.executionState == .done
        let unreadLabel =
            unread && !finished ? String(localized: "Unread", comment: "Agent has unread output; not proof of completion") : ""
        return [
            item.groupText, item.title, item.workspaceText, item.row.agentKind.spokenName, detail, unreadLabel, item.locationText,
        ].filter {
            !$0.isEmpty
        }.joined(separator: ", ")
    }

    @ViewBuilder
    private func rowMenu(_ item: AgentActivityPanelItem, canShowActions: Bool, controls: AgentPullRequestControls?, hasReminder: Bool)
        -> some View
    {
        if canShowActions {
            AgentCardMenu(
                isPresented: Binding(
                    get: { menuPaneID == item.id },
                    set: { if !$0 && menuPaneID == item.id { menuPaneID = nil } }),
                controls: controls,
                dismissReminder: hasReminder ? { onDismissReminder(item.row) } : nil)
        }
    }

    private func rowHeader(_ item: AgentActivityPanelItem, groupColor: Color, controls: AgentPullRequestControls?) -> some View {
        HStack(spacing: 6) {
            Button {
                navigate(to: item.row)
            } label: {
                HStack(spacing: 6) {
                    AgentTile(agent: item.row.agentKind.awAgentIcon, state: .idle, size: 20, badgeStyle: .collapsed)
                        .accessibilityHidden(true)
                    if compact {
                        Text(verbatim: item.title).awFont(AwFont.Interface.label).fontWeight(.semibold).lineLimit(2)
                    } else if !item.groupText.isEmpty {
                        Text(verbatim: item.groupText).foregroundColor(groupColor)
                            .awFont(AwFont.Mono.meta).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityHidden(true)
            if let controls, controls.hasBadge { controls }
        }
    }

    private func rowStatus(_ item: AgentActivityPanelItem, available: Bool, active: Bool, detail: String, unread: Bool) -> some View {
        let finished = available && active && item.row.section == .finished && item.row.executionState == .done
        let needsAttention = available && active && item.row.section == .needsYou
        let canMarkSeen = active && item.row.canMarkSeen
        let markSeenLabel = String(localized: "Mark \(item.title) as seen", comment: "Pane-specific mark-seen accessibility action")
        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                if available && active && item.row.state.awState == .thinking {
                    StatusDot(.thinking)
                        .frame(width: 10, height: 10)
                }
                Text(
                    finished
                        ? String(localized: "Finished", comment: "Agent execution completed; not a review verdict") : detail
                )
                .lineLimit(1)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(needsAttention ? Color.awesoMux.status.needs : Color.awesoMux.railText)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            if canMarkSeen || seenFocusID == item.id || seenAccessibilityID == item.id {
                Button(String(localized: "Mark as seen", comment: "Clear notification without approving a request")) {
                    onMarkSeen(item.row)
                }
                .buttonStyle(.plain)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(unread ? Color.awesoMux.status.needs : Color.awesoMux.railText)
                .accessibilityHint(
                    String(
                        localized: "Clears the notification; permission approval remains separate", comment: "Mark seen boundary hint")
                )
                .accessibilityLabel(markSeenLabel)
                .focusable()
                .focused($keyboardTarget, equals: .seen(item.id))
                .accessibilityFocused($seenAccessibilityID, equals: item.id)
                .onKeyPress(keys: [.space, .return], phases: .down) { press in
                    guard available, press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
                    onMarkSeen(item.row)
                    return .handled
                }
            }
        }
    }

    private func navigationButton(
        _ item: AgentActivityPanelItem, groupColor: Color, available: Bool, canShowActions: Bool, a11yLabel: String
    ) -> some View {
        let selected = selectedPaneID == item.id
        return Button {
            navigate(to: item.row)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                if compact {
                    compactLocationLabel(groupColor: groupColor, item: item)
                        .awFont(AwFont.Mono.meta).foregroundStyle(Color.awesoMux.railText).lineLimit(1)
                } else {
                    Text(verbatim: item.title).awFont(AwFont.Interface.label).lineLimit(2)
                }
                if !compact && !item.workspaceText.isEmpty {
                    Text(verbatim: item.workspaceText)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.railText)
                        .lineLimit(2)
                }
                if let host = item.remoteHost {
                    Text(verbatim: host)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.railText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($keyboardTarget, equals: .pane(item.id))
        .accessibilityFocused($accessibilityPaneID, equals: item.id)
        .onKeyPress(keys: [.space, .return], phases: .down) { press in
            guard available else { return .ignored }
            let modifiers = press.modifiers.subtracting(.capsLock)
            if canShowActions && press.key == .return && modifiers == .control {
                menuPaneID = item.id
                return .handled
            }
            guard modifiers.isEmpty else { return .ignored }
            navigate(to: item.row)
            return .handled
        }
        .accessibilityLabel(a11yLabel)
        .help("\(item.row.agentKind.shortName) · \(item.locationText)")
        .accessibilityHint(
            String(
                localized: "Goes to this agent's pane without answering or approving its request", comment: "Agent row navigation hint")
        )
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func compactLocationLabel(groupColor: Color, item: AgentActivityPanelItem) -> Text {
        guard !item.groupText.isEmpty else { return Text(verbatim: item.workspaceText) }
        var location = AttributedString(item.groupText)
        location.foregroundColor = groupColor
        if !item.workspaceText.isEmpty {
            location += AttributedString(" / \(item.workspaceText)")
        }
        return Text(location)
    }
}
