import SwiftUI

/// Keeps actions in reading order as a provider row narrows.
struct AgentActionFlowLayout: Layout {
    var spacing: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrangement(width: bounds.width, subviews: subviews)
        for (index, subview) in subviews.enumerated() {
            subview.place(
                at: CGPoint(x: bounds.minX + layout.origins[index].x, y: bounds.minY + layout.origins[index].y),
                anchor: .topLeading,
                proposal: ProposedViewSize(layout.sizes[index])
            )
        }
    }

    private struct Arrangement {
        let size: CGSize
        let origins: [CGPoint]
        let sizes: [CGSize]
    }

    private func arrangement(width: CGFloat?, subviews: Subviews) -> Arrangement {
        let finiteWidth = width.flatMap { $0.isFinite ? max(0, $0) : nil }
        let availableWidth = finiteWidth ?? .infinity
        var origins: [CGPoint] = []
        var sizes: [CGSize] = []
        var cursorX: CGFloat = 0
        var cursorY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = subview.sizeThatFits(ProposedViewSize(width: min(ideal.width, availableWidth), height: nil))
            if cursorX > 0, cursorX + size.width > availableWidth {
                cursorX = 0
                cursorY += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: cursorX, y: cursorY))
            sizes.append(size)
            usedWidth = max(usedWidth, cursorX + size.width)
            rowHeight = max(rowHeight, size.height)
            cursorX += size.width + spacing
        }
        return Arrangement(size: CGSize(width: finiteWidth ?? usedWidth, height: cursorY + rowHeight), origins: origins, sizes: sizes)
    }
}
