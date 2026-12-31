import AwesoMuxCore
import DesignSystem
import SwiftUI

struct AgentActivityPanelItem: Identifiable, Equatable {
    let row: AgentActivityRoster.Row
    let title: String
    let locationText: String
    let groupText: String
    let groupAccent: AwTintAccent?
    let workspaceText: String
    let remoteHost: String?

    var id: UUID { row.paneID }
}

/// A global pane index. Placement freezes during interaction, while labels stay live.
struct AgentActivityPanel: View {
    enum NavigationTarget: Hashable {
        case section(AgentActivityRoster.Section), pane(UUID), updates
    }

    enum KeyboardTarget: Hashable {
        case section(AgentActivityRoster.Section), pane(UUID), seen(UUID), updates
    }

    let items: [AgentActivityPanelItem]
    let scrollTarget: AgentDisplayState?
    let scrollRequestID: UUID
    let livePaneIDs: Set<UUID>
    let selectedPaneID: UUID?
    @Binding var collapsedSections: Set<AgentActivityRoster.Section>
    let tintedHighContrast: Bool
    let onSelect: (AgentActivityRoster.Row) -> Void
    let onMarkSeen: (AgentActivityRoster.Row) -> Void
    let onDismissReminder: (AgentActivityRoster.Row) -> Void
    var pullRequestControls: ((AgentActivityRoster.Row) -> AgentPullRequestControls?)?
    var compact = false

    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.awAccent) var accentResolver
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State var menuPaneID: UUID?
    @State private var heldIDs: [UUID] = []
    @State private var heldItems: [AgentActivityPanelItem] = []
    @State private var heldSections: [UUID: AgentActivityRoster.Section] = [:]
    @State private var pointerInside = false
    @FocusState var keyboardTarget: KeyboardTarget?
    @AccessibilityFocusState var accessibilityPaneID: UUID?
    @AccessibilityFocusState var seenAccessibilityID: UUID?
    @AccessibilityFocusState private var updatesAccessibilityFocused: Bool
    @AccessibilityFocusState private var accessibilitySection: AgentActivityRoster.Section?

    var seenFocusID: UUID? {
        if case let .seen(id) = keyboardTarget { id } else { nil }
    }

    private var interacting: Bool {
        pointerInside || menuPaneID != nil || keyboardTarget != nil || accessibilityPaneID != nil || seenAccessibilityID != nil
            || updatesAccessibilityFocused || accessibilitySection != nil
    }

    private var placedItems: [AgentActivityPanelItem] {
        let ranks = Dictionary(heldIDs.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let live = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let input = interacting ? heldItems.map { live[$0.id] ?? $0 } : items
        return input.enumerated().sorted { lhs, rhs in
            let leftSection = heldSections[lhs.element.id] ?? lhs.element.row.section
            let rightSection = heldSections[rhs.element.id] ?? rhs.element.row.section
            if leftSection != rightSection { return leftSection.rawValue < rightSection.rawValue }
            return (ranks[lhs.element.id] ?? heldIDs.count + lhs.offset) < (ranks[rhs.element.id] ?? heldIDs.count + rhs.offset)
        }.map(\.element)
    }

    private var hasPlacementUpdates: Bool {
        items.map(\.id) != heldIDs || items.contains { heldSections[$0.id] != $0.row.section }
    }

    static func navigationTargets(
        rows: [(UUID, AgentActivityRoster.Section)], collapsedSections: Set<AgentActivityRoster.Section>,
        livePaneIDs: Set<UUID>, hasUpdates: Bool
    ) -> [NavigationTarget] {
        var targets: [NavigationTarget] = []
        var sections = Set<AgentActivityRoster.Section>()
        for (id, section) in rows {
            if sections.insert(section).inserted {
                targets.append(.section(section))
                if hasUpdates && sections.count == 1 { targets.append(.updates) }
            }
            if !collapsedSections.contains(section) && livePaneIDs.contains(id) { targets.append(.pane(id)) }
        }
        if rows.isEmpty && hasUpdates { targets.append(.updates) }
        return targets
    }

    private var currentNavigationTargets: [NavigationTarget] {
        Self.navigationTargets(
            rows: placedItems.map { ($0.id, heldSections[$0.id] ?? $0.row.section) },
            collapsedSections: collapsedSections, livePaneIDs: livePaneIDs, hasUpdates: hasPlacementUpdates)
    }

    static func nextNavigationTarget(
        in targets: [NavigationTarget], keyboardFocus: NavigationTarget?, accessibilityFocus: NavigationTarget?, offset: Int
    ) -> NavigationTarget? {
        guard !targets.isEmpty else { return nil }
        let index = (keyboardFocus ?? accessibilityFocus).flatMap { targets.firstIndex(of: $0) } ?? (offset > 0 ? -1 : targets.count)
        return targets[max(0, min(targets.count - 1, index + offset))]
    }

    private var keyboardFocus: NavigationTarget? {
        switch keyboardTarget {
        case let .section(section): .section(section)
        case let .pane(id), let .seen(id): .pane(id)
        case .updates: .updates
        case nil: nil
        }
    }

    private var accessibilityFocus: NavigationTarget? {
        if let section = accessibilitySection { return .section(section) }
        if updatesAccessibilityFocused { return .updates }
        if let id = accessibilityPaneID ?? seenAccessibilityID { return .pane(id) }
        return nil
    }

    private func focus(_ target: NavigationTarget, keyboard: Bool = true, accessibility: Bool? = nil) {
        focusKeyboard(keyboard ? target : nil)
        focusAccessibility((accessibility ?? voiceOverEnabled) ? target : nil)
    }

    private func focusKeyboard(_ target: NavigationTarget?, retainedSeenID: UUID? = nil) {
        switch target {
        case let .section(section): keyboardTarget = .section(section)
        case let .pane(id): keyboardTarget = retainedSeenID == id ? .seen(id) : .pane(id)
        case .updates: keyboardTarget = .updates
        case nil: keyboardTarget = nil
        }
    }

    private func focusAccessibility(_ target: NavigationTarget?, retainedSeenID: UUID? = nil) {
        accessibilitySection = nil
        accessibilityPaneID = nil
        seenAccessibilityID = nil
        updatesAccessibilityFocused = false
        switch target {
        case let .section(section): accessibilitySection = section
        case let .pane(id):
            if retainedSeenID == id { seenAccessibilityID = id } else { accessibilityPaneID = id }
        case .updates: updatesAccessibilityFocused = true
        case nil: break
        }
    }

    private func scroll(to target: NavigationTarget, proxy: ScrollViewProxy) {
        switch target {
        case let .pane(id): proxy.scrollTo(id)
        case .section: proxy.scrollTo(target)
        case .updates: proxy.scrollTo("agent-placement-updates", anchor: .top)
        }
    }

    private func sectionButton(_ section: AgentActivityRoster.Section, count: Int) -> some View {
        let collapsed = collapsedSections.contains(section)
        let color: Color =
            section == .needsYou ? .awesoMux.status.needs : section == .working ? .awesoMux.status.thinking : .awesoMux.railText
        return Button {
            focus(.section(section))
            if collapsed { collapsedSections.remove(section) } else { collapsedSections.insert(section) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
                    .frame(width: 8)
                RoundedRectangle(cornerRadius: 1)
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text(section.label)
                    .awFont(AwFont.Mono.kicker)
                    .tracking(1)
                    .textCase(.uppercase)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !hasPlacementUpdates {
                    Text(count.formatted()).awFont(AwFont.Mono.meta)
                }
            }
            .foregroundStyle(Color.awesoMux.railText)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($keyboardTarget, equals: .section(section))
        .accessibilityFocused($accessibilitySection, equals: section)
        .accessibilityLabel(section.label)
        .accessibilityValue(
            [
                collapsed
                    ? String(localized: "Collapsed", comment: "Collapsed sidebar section")
                    : String(localized: "Expanded", comment: "Expanded sidebar section"),
                hasPlacementUpdates ? nil : count.formatted(),
            ].compactMap { $0 }.joined(separator: ", ")
        )
        .accessibilityAddTraits(.isHeader)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .space, .return], phases: .down) { press in
            // Arrow events carry the intrinsic function flag on macOS. Only
            // intentional shortcut modifiers should bypass section commands.
            guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) else { return .ignored }
            let collapse = press.key == .leftArrow || (press.key != .rightArrow && !collapsedSections.contains(section))
            if collapse { collapsedSections.insert(section) } else { collapsedSections.remove(section) }
            return .handled
        }
        .id(NavigationTarget.section(section))
    }
}

extension AgentActivityPanel {
    @ViewBuilder
    var body: some View {
        let placed = placedItems
        let sections = Dictionary(grouping: placed) { heldSections[$0.id] ?? $0.row.section }
        let liveIDs = Set(items.map(\.id))
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if placed.isEmpty && !hasPlacementUpdates {
                            Text(String(localized: "No agents to show", comment: "Empty global agent roster"))
                                .awFont(AwFont.Interface.label)
                                .foregroundStyle(Color.awesoMux.railText)
                                .padding(.vertical, 16)
                        }
                        if placed.isEmpty && hasPlacementUpdates {
                            placementUpdatesButton
                        }
                        // A single identity scope keeps the same button alive across section moves.
                        ForEach(placed) { item in
                            let section = heldSections[item.id] ?? item.row.section
                            if sections[section]?.first?.id == item.id {
                                HStack(spacing: 8) {
                                    sectionButton(section, count: sections[section]?.count ?? 0)
                                    if hasPlacementUpdates, placed.first?.id == item.id {
                                        placementUpdatesButton
                                    }
                                }
                                .foregroundStyle(Color.awesoMux.railText)
                                .padding(.top, placed.first?.id == item.id ? 8 : 14)
                                .padding(.bottom, 4)
                                .accessibilityElement(children: .contain)
                            }
                            if !collapsedSections.contains(section) {
                                row(item, available: livePaneIDs.contains(item.id), active: liveIDs.contains(item.id))
                                    .id(item.id)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .onChange(of: livePaneIDs, initial: true) { _, ids in
                    TerminalPRLinks.shared.retainPanes(ids)
                }
                .onAppear {
                    reconcilePlacement()
                    scroll(to: scrollTarget, proxy: proxy)
                }
                .onChange(of: items) { _, _ in if !interacting { reconcilePlacement() } }
                .onChange(of: interacting) { _, active in if !active { reconcilePlacement() } }
                .onChange(of: scrollTarget) { _, target in scroll(to: target, proxy: proxy) }
                .onChange(of: scrollRequestID) { _, _ in
                    reconcilePlacement()
                    scroll(to: scrollTarget, proxy: proxy)
                }
            }
            .onHover { pointerInside = $0 }
            .onMoveCommand { direction in
                guard direction == .up || direction == .down else { return }
                let targets = currentNavigationTargets
                guard
                    let target = Self.nextNavigationTarget(
                        in: targets, keyboardFocus: keyboardFocus, accessibilityFocus: accessibilityFocus,
                        offset: direction == .down ? 1 : -1)
                else { return }
                focus(target)
                scroll(to: target, proxy: proxy)
            }
            .accessibilityElement(children: .contain)
        }
        .frame(maxHeight: .infinity)
        .focusSection()
        .accessibilityLabel(String(localized: "Agents", comment: "Global agent sidebar"))
    }

    private var placementUpdatesButton: some View {
        Button(String(localized: "Show updates", comment: "Apply deferred agent-list placement changes")) {
            applyPlacementUpdates()
        }
        .buttonStyle(.plain)
        .awFont(AwFont.Mono.meta)
        .foregroundStyle(Color.awesoMux.status.needs)
        .accessibilityLabel(
            String(localized: "New activity — show updates", comment: "Apply deferred agent-list placement changes")
        )
        .focusable()
        .id("agent-placement-updates")
        .focused($keyboardTarget, equals: .updates)
        .accessibilityFocused($updatesAccessibilityFocused)
        .onKeyPress(keys: [.space, .return], phases: .down) { press in
            guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
            applyPlacementUpdates()
            return .handled
        }
    }

    private func clearPanelFocus() {
        focusKeyboard(nil)
        focusAccessibility(nil)
    }

    func navigate(to row: AgentActivityRoster.Row) {
        clearPanelFocus()
        // Let SwiftUI release its responder before the AppKit terminal takes focus.
        DispatchQueue.main.async { onSelect(row) }
    }

    private func reconcilePlacement() {
        let previousKeyboard = keyboardFocus
        let previousAccessibility = accessibilityFocus
        let previousSeenKeyboard = seenFocusID
        let previousSeenAccessibility = seenAccessibilityID
        let previousTargets = currentNavigationTargets
        heldIDs = items.map(\.id)
        heldItems = items
        heldSections = Dictionary(items.map { ($0.id, $0.row.section) }, uniquingKeysWith: { first, _ in first })
        guard previousKeyboard != nil || previousAccessibility != nil else { return }
        let targets = currentNavigationTargets
        guard !targets.isEmpty else { clearPanelFocus(); return }
        func target(after previous: NavigationTarget) -> NavigationTarget {
            targets.contains(previous) ? previous : targets[min(previousTargets.firstIndex(of: previous) ?? 0, targets.count - 1)]
        }
        DispatchQueue.main.async {
            if let previousKeyboard, keyboardFocus == previousKeyboard {
                focusKeyboard(target(after: previousKeyboard), retainedSeenID: previousSeenKeyboard)
            }
            if let previousAccessibility, accessibilityFocus == previousAccessibility {
                focusAccessibility(target(after: previousAccessibility), retainedSeenID: previousSeenAccessibility)
            }
        }
    }

    private func applyPlacementUpdates() {
        reconcilePlacement()
        let target = items.first(where: { $0.row.section == .needsYou }) ?? items.first
        // Applying updates can replace the pane that hosts a section header.
        // Wait for the new control to register before the explicit action
        // restores focus to the next visible destination.
        DispatchQueue.main.async {
            if let target {
                focus(collapsedSections.contains(target.row.section) ? .section(target.row.section) : .pane(target.id))
            } else {
                clearPanelFocus()
            }
        }
    }

    private func scroll(to state: AgentDisplayState?, proxy: ScrollViewProxy) {
        guard let state, let target = items.first(where: { state == .needsAttention ? $0.row.section == .needsYou : $0.row.state == state })
        else { return }
        if collapsedSections.contains(target.row.section) {
            proxy.scrollTo(NavigationTarget.section(target.row.section), anchor: .top)
        } else {
            proxy.scrollTo(target.id, anchor: .top)
        }
    }
}
