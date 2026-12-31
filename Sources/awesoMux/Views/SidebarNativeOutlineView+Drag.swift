import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension SidebarNativeOutlineView.Coordinator: NSOutlineViewDataSource, NSOutlineViewDelegate {
    typealias Node = SidebarNativeOutlineView.Node
    typealias Key = SidebarNativeOutlineView.Key

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Node)?.children.count ?? roots.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Node)?.children ?? roots)[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.isGroup == true }
    func outlineView(_ outlineView: NSOutlineView, objectValueFor tableColumn: NSTableColumn?, byItem item: Any?) -> Any? {
        (item as? Node)?.displayText
    }
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let node = item as? Node else { return 30 }
        if hostedHeights[node.key] == nil { updateHostedRow(node.key) }
        return cachedHeight(for: node.key)
    }
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        latest?.content == nil ? nil : SidebarNativeOutlineView.HostedRow()
    }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        if let cell = hostedCells[node.key] ?? updateHostedRow(node.key) { return cell }
        let label = NSTextField(labelWithString: node.displayText)
        label.font = .systemFont(ofSize: node.isGroup ? 12 : 13, weight: node.isGroup ? .semibold : .regular)
        label.textColor = node.isGroup ? .secondaryLabelColor : .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = node.isGroup ? 1 : 2
        return label
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp: return
        default: break
        }
        guard !applying, let outline, let latest,
            let node = outline.item(atRow: outline.selectedRow) as? Node,
            case let .workspace(id) = node.key, latest.selectedID != id
        else { return }
        latest.keyboardSelect(id)
    }
    @objc func activateRow(_ sender: NSOutlineView) {
        guard let node = sender.item(atRow: sender.clickedRow) as? Node else { return }
        activate(node)
    }
    func activate(_ node: Node) {
        guard source == nil, let outline, let latest else { return }
        switch node.key {
        case let .group(id):
            latest.activateGroup(id)
            latest.collapse(id, outline.isItemExpanded(node))
        case let .workspace(id): latest.select(id)
        case let .newWorkspace(id): latest.createWorkspace(id)
        }
    }
    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        source == nil
    }
    func outlineViewItemDidExpand(_ notification: Notification) { expansionChanged(notification, collapsed: false) }
    func outlineViewItemDidCollapse(_ notification: Notification) { expansionChanged(notification, collapsed: true) }
    private func expansionChanged(_ notification: Notification, collapsed: Bool) {
        guard !applying, source == nil, let node = notification.userInfo?["NSObject"] as? Node,
            case let .group(id) = node.key
        else { return }
        latest?.collapse(id, collapsed)
    }
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? Node else { return nil }
        if case .newWorkspace = node.key { return nil }
        let writer = NSPasteboardItem()
        writer.setString(node.key.payload, forType: Self.type)
        return writer
    }
    func groupDragImage(for group: Node) -> NSImage? {
        let keys =
            [group.key]
            + group.children.compactMap { child -> Key? in
                if case .workspace = child.key { return child.key }
                return nil
            }.prefix(3)
        let images = keys.compactMap { key -> NSImage? in
            guard let cell = updateHostedRow(key) else { return nil }
            let size = NSSize(width: width, height: max(1, cell.host.fittingSize.height))
            let originalFrame = cell.frame
            defer { cell.frame = originalFrame; cell.layoutSubtreeIfNeeded() }
            cell.frame.size = size
            cell.layoutSubtreeIfNeeded()
            guard let bitmap = cell.bitmapImageRepForCachingDisplay(in: cell.bounds) else { return nil }
            cell.cacheDisplay(in: cell.bounds, to: bitmap)
            let image = NSImage(size: size)
            image.addRepresentation(bitmap)
            return image
        }
        guard let header = images.first else { return nil }
        let cards = Array(images.dropFirst())
        let height = header.size.height + (cards.first?.size.height ?? 0) + CGFloat(max(0, cards.count - 1)) * 16
        return NSImage(size: NSSize(width: width, height: height), flipped: true) { rect in
            for (index, card) in cards.enumerated().reversed() {
                card.draw(
                    in: NSRect(x: 0, y: header.size.height + CGFloat(index) * 16, width: rect.width, height: card.size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            header.draw(
                in: NSRect(origin: .zero, size: header.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                hints: nil)
            return true
        }
    }
    func outlineView(
        _ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
        forItems draggedItems: [Any]
    ) {
        guard draggedItems.count == 1, let node = draggedItems.first as? Node, let latest else { return }
        source = node
        dragActivity.kind = node.isGroup ? .group : .workspace
        latest.dragActivityChanged(dragActivity.kind)
        frozenShape = shape(latest.groups)
        if node.isGroup {
            if let image = groupDragImage(for: node) {
                session.enumerateDraggingItems(options: [], for: outlineView, classes: [NSPasteboardItem.self], searchOptions: [:]) {
                    item, _, _ in
                    var frame = item.draggingFrame
                    frame.size = image.size
                    item.setDraggingFrame(frame, contents: image)
                }
            }
            outlineView.collapseItem(node)
        }
        let row = outlineView.row(forItem: node)
        if row >= 0 { outlineView.hideRows(at: IndexSet(integer: row), withAnimation: []) }
        frozenGroupFrames = [:]
        if node.isGroup {
            for root in roots where root !== node {
                guard case let .group(id) = root.key else { continue }
                let first = outlineView.row(forItem: root)
                guard first >= 0 else { continue }
                let last = root.children.last.map { outlineView.row(forItem: $0) } ?? first
                let block = outlineView.rect(ofRow: first).union(outlineView.rect(ofRow: max(first, last)))
                let targetSpace = outlineView.enclosingScrollView?.contentView ?? outlineView
                frozenGroupFrames[id] = outlineView.convert(block, to: targetSpace)
            }
        }
    }
    private func destination(_ outline: NSOutlineView, info: any NSDraggingInfo, item: Any?, index: Int) -> (Node?, Int)? {
        guard let latest else { return nil }
        let nativeSource = info.draggingSource as? NSOutlineView === outline
        if nativeSource {
            guard let source, frozenShape == shape(latest.groups),
                info.draggingPasteboard.string(forType: Self.type) == source.key.payload
            else { return nil }
        } else {
            guard info.draggingSource is SidebarWorkspaceDragSource.DragSourceView,
                Self.externalID(info: info, latest: latest) != nil
            else { return nil }
        }
        let proposed = item as? Node
        if nativeSource, let source, source.isGroup {
            let targetSpace = outline.enclosingScrollView?.contentView ?? outline
            let point = targetSpace.convert(info.draggingLocation, from: nil)
            guard case let .group(id) = source.key,
                let target = SidebarNativeOutlineView.groupInsertionIndex(
                    y: point.y, sourceID: id, groupIDs: latest.groups.map(\.id), frames: frozenGroupFrames
                )
            else { return nil }
            // Native gap feedback moves headers; resolve against whole blocks frozen before it opens.
            return (nil, target)
        }
        if let proposed, proposed.isGroup {
            return (proposed, min(max(index, 0), workspaceCount(in: proposed)))
        }
        if let proposed, let group = outline.parent(forItem: proposed) as? Node,
            let child = group.children.firstIndex(where: { $0 === proposed })
        {
            let point = outline.convert(info.draggingLocation, from: nil)
            let after = point.y > outline.rect(ofRow: outline.row(forItem: proposed)).midY
            return (group, min(child + (after ? 1 : 0), workspaceCount(in: group)))
        }
        guard !roots.isEmpty else { return nil }
        let group = roots[min(max(index - 1, 0), roots.count - 1)]
        return (group, index <= 0 ? 0 : workspaceCount(in: group))
    }
    private static func externalID(info: any NSDraggingInfo, latest: SidebarNativeOutlineView) -> UUID? {
        SidebarNativeOutlineView.externalWorkspaceID(
            data: info.draggingPasteboard.data(forType: .init(UTType.utf8PlainText.identifier)), expected: latest.incomingWorkspace
        )
    }
    private func workspaceCount(in group: Node) -> Int {
        group.children.filter { if case .workspace = $0.key { true } else { false } }.count
    }
    func outlineView(
        _ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard let (parent, child) = destination(outlineView, info: info, item: item, index: index) else { return [] }
        // AppKit can propose a gap in the previous group at the edge of a collapsed header.
        // Target the header itself so opening a child gap doesn't shift it under the pointer.
        if parent != nil {
            let row = outlineView.row(at: outlineView.convert(info.draggingLocation, from: nil))
            if row >= 0, let header = outlineView.item(atRow: row) as? Node, header.isGroup,
                !outlineView.isItemExpanded(header)
            {
                outlineView.setDropItem(header, dropChildIndex: -1)
                return .move
            }
        }
        outlineView.setDropItem(parent, dropChildIndex: child)
        return .move
    }
    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let (parent, child) = destination(outlineView, info: info, item: item, index: index),
            let latest
        else { return false }
        let key = source?.key ?? Self.externalID(info: info, latest: latest).map(Key.workspace)
        guard let key else { return false }
        switch key {
        case let .group(id):
            latest.moveGroup(id, child)
        case let .workspace(id):
            guard let parent, case let .group(groupID) = parent.key else { return false }
            let from = parent.children.firstIndex(where: { $0.key == key })
            let target = from.map { $0 < child ? child - 1 : child } ?? child
            if target != from { latest.moveWorkspace(id, groupID, target) }
            latest.collapse(groupID, false)
        case .newWorkspace: return false
        }
        return true
    }
    func outlineView(
        _ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        finishDrag()
    }
    func finishDrag() {
        source = nil
        frozenGroupFrames = [:]
        // Native gap bookkeeping continues after the source-end callback returns.
        DispatchQueue.main.async { [self] in
            guard source == nil else { return }
            defer {
                dragActivity.kind = nil
                latest?.dragActivityChanged(nil)
            }
            guard let outline else { return }
            outline.unhideRows(at: outline.hiddenRowIndexes, withAnimation: [])
            self.applyLatest()
            self.applyHostedHeightChanges()
            outline.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<outline.numberOfRows))
        }
    }
}
