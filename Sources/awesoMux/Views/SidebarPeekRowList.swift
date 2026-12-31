import DesignSystem
import SwiftUI

protocol SidebarPeekItem: Identifiable {
    var isActive: Bool { get }
    var unread: Int { get }
}

extension SessionPeekItem: SidebarPeekItem {}
extension PanePeekItem: SidebarPeekItem {}

struct SidebarPeekRowList<Item: SidebarPeekItem, Content: View>: View {
    let items: [Item]
    let onSelect: (Item.ID) -> Void
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        if items.count > SidebarPeekMetrics.maxVisibleRows {
            let activeID = items.first(where: \.isActive)?.id
            ScrollViewReader { proxy in
                ScrollView {
                    rows
                }
                .frame(maxHeight: CGFloat(SidebarPeekMetrics.maxVisibleRows) * SidebarPeekMetrics.rowHeight)
                .onChange(of: activeID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        } else {
            rows
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(items) { item in
                Button {
                    onSelect(item.id)
                } label: {
                    HStack(spacing: 8) {
                        content(item)

                        Spacer(minLength: 6)

                        if item.unread > 0 {
                            AwPill("\(item.unread)", state: .needs, baseSurface: pillBaseSurface(for: item))
                        }
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 6)
                    .background(
                        item.isActive ? Color.awesoMux.surface.hover : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func pillBaseSurface(for item: Item) -> Color {
        guard item.isActive else { return Color.awesoMux.surface.elevated }
        return Color.awesoMux.composited(Color.awesoMux.surface.hover, over: Color.awesoMux.surface.elevated)
    }
}
