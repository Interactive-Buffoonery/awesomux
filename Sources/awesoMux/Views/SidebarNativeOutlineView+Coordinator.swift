import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension SidebarNativeOutlineView {
    @MainActor
    final class Coordinator: NSObject {
        static let type = NSPasteboard.PasteboardType("com.interactivebuffoonery.awesomux.sidebar-outline")
        weak var outline: NSOutlineView?
        var latest: SidebarNativeOutlineView?
        var environment = EnvironmentValues()
        var width: CGFloat = 276
        var source: Node?
        let dragActivity = SidebarNativeDragActivity()
        var roots: [Node] = []
        private var nodes: [Key: Node] = [:]
        var frozenShape: [[Key]] = []
        var frozenGroupFrames: [UUID: CGRect] = [:]
        private var renderedShape: [[Key]] = []
        var applying = false
        private var revealedKeyboardKey: Key?
        var hostedCells: [Key: HostedCell] = [:]
        var hostedHeights: [Key: CGFloat] = [:]
        private var pendingHeights: [Key: CGFloat] = [:]
        private var heightPassScheduled = false
        func shape(_ groups: [Group]) -> [[Key]] {
            groups.map {
                [.group($0.id)] + $0.workspaces.map { .workspace($0.id) } + (latest?.content == nil ? [] : [.newWorkspace($0.id)])
            }
        }
        private func node(_ key: Key) -> Node {
            if let node = nodes[key] { return node }
            let node = Node(key)
            nodes[key] = node
            return node
        }

        @discardableResult
        func updateHostedRow(_ key: Key, remeasure: Bool = false) -> HostedCell? {
            guard let content = latest?.content else { return nil }
            let cell = hostedCells[key] ?? HostedCell(root: AnyView(EmptyView()))
            let cellID = ObjectIdentifier(cell)
            let width = self.width
            // Measure the ideal vertical size even while AppKit is still assigning
            // the old row height. Observation also catches updates within the host.
            let root = AnyView(
                content(key)
                    .environment(\.isNativeSidebarRow, true)
                    .environment(dragActivity)
                    .environment(\.self, environment)
                    .frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: { [weak self] height in
                        self?.hostedHeightChanged(height, for: key, cellID: cellID, width: width)
                    }
            )
            hostedCells[key] = cell
            cell.host.rootView = root
            if remeasure || hostedHeights[key] == nil {
                hostedHeights[key] = max(1, cell.host.fittingSize.height)
            }
            return cell
        }

        func refreshHostedRows(remeasure: Bool = false) {
            guard let latest else { return }
            let hostedRoots = latest.content == nil ? [] : roots
            let visibleKeys = Set(
                hostedRoots.flatMap { root -> [Key] in
                    guard case let .group(id) = root.key else { return [] }
                    return [root.key] + (latest.collapsedIDs.contains(id) ? [] : root.children.map(\.key))
                }
            )
            hostedCells = hostedCells.filter { visibleKeys.contains($0.key) }
            hostedHeights = hostedHeights.filter { visibleKeys.contains($0.key) }
            pendingHeights = remeasure ? [:] : pendingHeights.filter { visibleKeys.contains($0.key) }
            for key in visibleKeys { updateHostedRow(key, remeasure: remeasure) }
        }

        private func hostedHeightChanged(_ height: CGFloat, for key: Key, cellID: ObjectIdentifier, width: CGFloat) {
            guard width == self.width, let cell = hostedCells[key], ObjectIdentifier(cell) == cellID else { return }
            let height = max(1, height)
            guard pendingHeights[key] != nil || hostedHeights[key] != height else { return }
            pendingHeights[key] = height
            guard !heightPassScheduled, source == nil else { return }
            heightPassScheduled = true
            // Exit SwiftUI layout before invalidating AppKit rows and the outer size.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.heightPassScheduled = false
                self.applyHostedHeightChanges()
            }
        }

        func applyHostedHeightChanges() {
            guard source == nil, let outline, !pendingHeights.isEmpty else { return }
            let heights = pendingHeights
            pendingHeights = [:]
            var changedRows = IndexSet()
            for (key, height) in heights where hostedHeights[key] != height {
                hostedHeights[key] = height
                guard let node = nodes[key] else { continue }
                let row = outline.row(forItem: node)
                if row >= 0 { changedRows.insert(row) }
            }
            if !changedRows.isEmpty {
                outline.noteHeightOfRows(withIndexesChanged: changedRows)
                outline.enclosingScrollView?.invalidateIntrinsicContentSize()
            }
        }

        func cachedHeight(for key: Key) -> CGFloat {
            if let height = hostedHeights[key] { return height }
            if case .group = key { return 30 }
            return 55
        }
        func applyLatest() {
            guard let latest, let outline else { return }
            outline.intercellSpacing = NSSize(width: 0, height: latest.rowSpacing)
            applying = true
            defer { applying = false }
            roots = latest.groups.map { group in
                let parent = node(.group(group.id))
                parent.title = group.name
                parent.children = group.workspaces.map { workspace in
                    let child = node(.workspace(workspace.id))
                    child.title = workspace.title
                    child.path = workspace.path
                    return child
                }
                if latest.content != nil { parent.children.append(node(.newWorkspace(group.id))) }
                return parent
            }
            let validKeys = Set(shape(latest.groups).flatMap { $0 })
            nodes = nodes.filter { validKeys.contains($0.key) }
            let oldHeights = hostedHeights
            refreshHostedRows()
            let nextShape = shape(latest.groups)
            if renderedShape != nextShape {
                renderedShape = nextShape
                outline.reloadData()
            }
            for root in roots {
                guard case let .group(id) = root.key else { continue }
                if latest.collapsedIDs.contains(id) { outline.collapseItem(root) } else { outline.expandItem(root) }
            }
            if oldHeights != hostedHeights {
                outline.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<outline.numberOfRows))
                outline.enclosingScrollView?.invalidateIntrinsicContentSize()
            }
            refreshSelection(in: outline, latest: latest)
        }

        private func refreshSelection(in outline: NSOutlineView, latest: SidebarNativeOutlineView) {
            for row in 0..<outline.numberOfRows {
                if let node = outline.item(atRow: row) as? Node,
                    let label = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTextField
                {
                    label.stringValue = node.displayText
                }
            }
            if let id = latest.selectedID, let selected = nodes[.workspace(id)] {
                let row = outline.row(forItem: selected)
                if row >= 0 {
                    outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                } else {
                    outline.deselectAll(nil)
                }
            } else {
                outline.deselectAll(nil)
            }
            revealKeyboardTarget()
        }

        func revealKeyboardTarget() {
            guard let latest, let outline else { return }
            if latest.keyboardFocusedKey != revealedKeyboardKey {
                revealedKeyboardKey = nil
                if outline.enclosingScrollView?.superview != nil,
                    let key = latest.keyboardFocusedKey, let focused = nodes[key]
                {
                    let row = outline.row(forItem: focused)
                    if row >= 0 {
                        // Every row fits the inner clip; reveal it in the actual outer viewport.
                        _ = outline.scrollToVisible(outline.rect(ofRow: row))
                        revealedKeyboardKey = key
                    }
                }
            }
        }
    }
}
