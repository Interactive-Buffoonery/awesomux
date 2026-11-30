import AwesoMuxCore
import DesignSystem
import SwiftUI

struct MissionControlView: View {
    let groups: [SessionGroup]
    let selectedSessionID: TerminalSession.ID?
    let onSelectPane: (TerminalSession.ID, UUID) -> Void
    let onDismiss: () -> Void

    @FocusState private var focusedPane: UUID?
    @FocusState private var closeFocused: Bool
    @State private var visiblePaneIDs: Set<UUID> = []

    private struct Leaf: Identifiable {
        var id: UUID
        var rect: CGRect
        var location: [String]
        var documentTitle: String?
    }

    private struct Card: Identifiable {
        let groupName: String
        let session: TerminalSession
        var id: UUID { session.id }
        let leaves: [Leaf]
    }

    private func leaves(in layout: TerminalPaneLayout, rect: CGRect, location: [String] = []) -> [Leaf] {
        switch layout {
        case .pane(let pane):
            return [Leaf(id: pane.id, rect: rect, location: location)]
        case .documentGroup(let group):
            return [
                Leaf(id: group.id, rect: rect, location: location, documentTitle: group.selectedTab?.title ?? String(localized: "Files"))
            ]
        case .split(let split):
            let vertical = split.orientation == .vertical
            let length = vertical ? rect.width : rect.height
            let parts = rect.divided(atDistance: length * split.firstFraction, from: vertical ? .minXEdge : .minYEdge)
            let firstSide = vertical ? String(localized: "Left") : String(localized: "Top")
            let secondSide = vertical ? String(localized: "Right") : String(localized: "Bottom")
            return leaves(in: split.first, rect: parts.slice, location: location + [firstSide])
                + leaves(in: split.second, rect: parts.remainder, location: location + [secondSide])
        }
    }

    private var initialPaneID: UUID? {
        let sessions = groups.flatMap(\.sessions)
        return (sessions.first { $0.id == selectedSessionID } ?? sessions.first)?.activePaneID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.3.group")
                    .foregroundStyle(Color.aw.accent)
                    .accessibilityHidden(true)
                Text(String(localized: "Mission Control"))
                    .awFont(AwFont.UI.title)
                    .foregroundStyle(Color.aw.titlebarText)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .foregroundStyle(Color.aw.titlebarText)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Close Mission Control"))
                .focused($closeFocused)
                .accessibilityLabel(String(localized: "Close Mission Control"))
            }
            .padding(.horizontal, AwSpacing.panelPadding)
            .frame(minHeight: AwSpacing.titlebar)
            .background(LinearGradient(colors: [Color.aw.surface.chrome2, Color.aw.surface.chrome], startPoint: .top, endPoint: .bottom))
            .overlay(alignment: .bottom) { Rectangle().fill(Color.aw.border2).frame(height: 0.5) }
            GeometryReader { geometry in
                let spacing: CGFloat = 12
                let availableWidth = geometry.size.width - 2 * AwSpacing.panelPadding
                let columns = max(1, Int((availableWidth + spacing) / (240 + spacing)))
                let width = max(1, (availableWidth - spacing * CGFloat(columns - 1)) / CGFloat(columns))
                let height = max(110, min(180, width * 0.52))
                let cards = groups.flatMap { group in
                    group.sessions.map { session in
                        Card(
                            groupName: group.name, session: session,
                            leaves: leaves(in: session.layout, rect: CGRect(x: 0, y: 0, width: width, height: height)))
                    }
                }
                let paneIDs = cards.flatMap { $0.leaves.filter { $0.documentTitle == nil }.map(\.id) }
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: spacing) {
                            if cards.isEmpty {
                                Text(String(localized: "No workspaces to show"))
                                    .awFont(AwFont.UI.meta)
                                    .foregroundStyle(Color.aw.text2)
                            }
                            ForEach(0..<((cards.count + columns - 1) / columns), id: \.self) { row in
                                HStack(alignment: .top, spacing: spacing) {
                                    ForEach(cards[(row * columns)..<min(cards.count, (row + 1) * columns)]) { card in
                                        cardView(card, width: width, height: height)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, AwSpacing.panelPadding)
                        .padding(.vertical, 14)
                    }
                    .onChange(of: paneIDs) { _, ids in
                        guard !closeFocused, focusedPane.map(ids.contains) != true else { return }
                        focusedPane = initialPaneID.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
                        if focusedPane == nil { closeFocused = true }
                    }
                    .onChange(of: focusedPane) { _, id in
                        // Leave a visible target under the pointer for the second click.
                        // Keyboard traversal still reveals panes outside the viewport.
                        if let id, !visiblePaneIDs.contains(id) { scroll.scrollTo(id) }
                    }
                    .onMoveCommand { direction in
                        move(direction, cards: cards, columns: columns, width: width, height: height, spacing: spacing)
                    }
                }
                .safeAreaInset(edge: .bottom, alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        if let focusedPane, let card = cards.first(where: { $0.leaves.contains { $0.id == focusedPane } }) {
                            LiveTitleScope(sessionID: card.id, reads: .everything) { titles in
                                if let item = PanePeekItem.items(for: card.session, liveTitles: titles).first(where: {
                                    $0.id == focusedPane
                                }) {
                                    Text(paneDetails(item))
                                        .awFont(AwFont.Mono.meta)
                                        .foregroundStyle(Color.aw.text2)
                                        .lineLimit(2)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                        Spacer(minLength: 8)
                        HStack(spacing: 6) {
                            if focusedPane != nil {
                                KBD("↵")
                                Text("Focus")
                            }
                            KBD("Esc")
                            Text("Dismiss")
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(
                            focusedPane == nil
                                ? String(localized: "Escape to dismiss.")
                                : String(localized: "Return to focus the selected pane. Escape to dismiss."))
                    }
                    .awFont(AwFont.Mono.kbd)
                    .foregroundStyle(Color.aw.text2)
                    .padding(.horizontal, AwSpacing.panelPadding)
                    .padding(.vertical, 6)
                    .frame(minHeight: AwSpacing.footerChrome)
                    .background(Color.aw.surface.chrome)
                    .overlay(alignment: .top) { Rectangle().fill(Color.aw.border).frame(height: 0.5) }
                }
            }
        }
        .foregroundStyle(Color.aw.text)
        .background(Color.aw.surface.window)

        .task {
            // The sheet picks its first focusable pane during attachment. Apply the active
            // terminal selection after that pass, when the destination buttons exist.
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedPane = initialPaneID
            if focusedPane == nil { closeFocused = true }
        }
        .onExitCommand(perform: onDismiss)
    }

    private func cardView(_ card: Card, width: CGFloat, height: CGFloat) -> some View {
        LiveTitleScope(sessionID: card.id, reads: .everything) { titles in
            let workspace = titles.workspaceTitle(for: card.session)
            let items = Dictionary(
                PanePeekItem.items(for: card.session, liveTitles: titles).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(workspace).awFont(AwFont.UI.label).fontWeight(.semibold)
                    Spacer(minLength: 4)
                    Text(card.groupName).awFont(AwFont.Mono.meta).foregroundStyle(Color.aw.text)
                }
                .lineLimit(1)
                .frame(height: 24)
                ZStack(alignment: .topLeading) {
                    ForEach(card.leaves) { leaf in
                        Group {
                            if let item = items[leaf.id] {
                                paneButton(item, workspace: workspace, card: card, location: leaf.location)
                            } else if let title = leaf.documentTitle {
                                Label(title, systemImage: "doc").awFont(AwFont.UI.meta).lineLimit(1)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(Color.aw.surface.elevated, in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                        .frame(width: max(0, leaf.rect.width - 4), height: max(0, leaf.rect.height - 4))
                        .clipped()
                        .position(x: leaf.rect.midX, y: leaf.rect.midY)
                        .id(leaf.id)
                    }
                }
                .frame(width: width, height: height)
            }
            .frame(width: width)
        }
    }

    private func paneDetails(_ item: PanePeekItem) -> String {
        [item.title, item.agentShortName, item.state.label, item.remoteHost].compactMap { $0 }.joined(separator: " · ")
    }

    private func paneButton(_ item: PanePeekItem, workspace: String, card: Card, location: [String]) -> some View {
        Button {
            focusedPane = item.id
        } label: {
            HStack(spacing: 5) {
                AgentTile(agent: item.agent, state: item.state, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).awFont(AwFont.UI.meta).fontWeight(.semibold)
                    Text(item.state.label).awFont(AwFont.Mono.kbd).foregroundStyle(Color.aw.text)
                }
                .lineLimit(1)
            }
            .padding(4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                item.state.isLoud ? item.state.color.opacity(0.20) : Color.aw.surface.elevated,
                in: RoundedRectangle(cornerRadius: AwRadius.button)
            )
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.button)
                    .strokeBorder(Color.aw.border2, lineWidth: 1)
            }
            .overlay(alignment: .topTrailing) {
                if focusedPane == item.id {
                    Image(systemName: "arrow.turn.down.left")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.aw.text)
                        .padding(4)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { onSelectPane(card.id, item.id) })
        .onScrollVisibilityChange(threshold: 0.001) { visible in
            if visible {
                visiblePaneIDs.insert(item.id)
            } else {
                visiblePaneIDs.remove(item.id)
            }
        }
        .help(paneDetails(item))
        .focusable()
        .focused($focusedPane, equals: item.id)
        .focusEffectDisabled()
        .awFocusRing(focusedPane == item.id, cornerRadius: AwRadius.button)
        .onKeyPress(keys: [.return, .space]) { _ in
            onSelectPane(card.id, item.id)
            return .handled
        }
        .accessibilityLabel(
            String(
                localized:
                    "\(workspace), \(card.groupName), \(item.agentShortName), pane \(item.paneNumber), \(item.title), \(item.state.label)")
        )
        .accessibilityAction { onSelectPane(card.id, item.id) }
        .accessibilityValue((location + [item.remoteHost].compactMap { $0 }).joined(separator: ", "))
    }

    private func move(_ direction: MoveCommandDirection, cards: [Card], columns: Int, width: CGFloat, height: CGFloat, spacing: CGFloat) {
        let horizontal = direction == .left || direction == .right
        let sign: CGFloat = direction == .left || direction == .up ? -1 : 1
        var positions: [(id: UUID, rect: CGRect)] = []
        for (index, card) in cards.enumerated() {
            let x = CGFloat(index % columns) * (width + spacing)
            let y = CGFloat(index / columns) * (height + 28 + spacing)
            positions += card.leaves.filter { $0.documentTitle == nil }.map { ($0.id, $0.rect.offsetBy(dx: x, dy: y)) }
        }
        guard let origin = positions.first(where: { $0.id == focusedPane })?.rect else { return }
        let candidates = positions.compactMap { candidate -> (id: UUID, gap: CGFloat, cross: CGFloat)? in
            let dx = candidate.rect.midX - origin.midX
            let dy = candidate.rect.midY - origin.midY
            let forward = (horizontal ? dx : dy) * sign
            guard forward > 0.5 else { return nil }
            let cross = abs(horizontal ? dy : dx)
            let crossSpan = horizontal ? origin.height + candidate.rect.height : origin.width + candidate.rect.width
            // A horizontal arrow stays in its visual row; a vertical arrow stays in its column.
            guard cross < crossSpan / 2 - 0.001 else { return nil }
            let alongSpan = horizontal ? origin.width + candidate.rect.width : origin.height + candidate.rect.height
            return (candidate.id, max(0, forward - alongSpan / 2), cross)
        }
        if let next = candidates.min(by: { ($0.gap, $0.cross) < ($1.gap, $1.cross) }) {
            focusedPane = next.id
        }
    }
}
