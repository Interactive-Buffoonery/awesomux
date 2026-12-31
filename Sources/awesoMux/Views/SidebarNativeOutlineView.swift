import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class SidebarNativeDragActivity {
    var kind: SidebarDragKind?
}

/// Hosts existing sidebar rows while AppKit owns hierarchy layout and drag feedback.
struct SidebarNativeOutlineView: NSViewRepresentable {
    static func groupInsertionIndex(y pointerY: CGFloat, sourceID: UUID, groupIDs: [UUID], frames: [UUID: CGRect]) -> Int? {
        guard groupIDs.contains(sourceID), groupIDs.filter({ $0 != sourceID }).allSatisfy({ (frames[$0]?.height ?? 0) > 0 }) else {
            return nil
        }
        for (index, id) in groupIDs.enumerated() where id != sourceID {
            if pointerY <= frames[id]!.midY { return index }
        }
        return groupIDs.count
    }

    static func externalWorkspaceID(data: Data?, expected: WorkspaceDragItem?) -> UUID? {
        guard let data, let expected,
            let item = WorkspaceDragItem(data: data, expectedDragID: expected.dragID), item.sessionID == expected.sessionID
        else { return nil }
        return item.sessionID
    }

    struct Workspace: Equatable {
        let id: UUID
        let title: String
        let path: String
    }
    struct Group: Equatable {
        let id: UUID
        let name: String
        let workspaces: [Workspace]
    }
    let groups: [Group]
    let collapsedIDs: Set<UUID>
    let selectedID: UUID?
    let select: (UUID) -> Void
    let collapse: (UUID, Bool) -> Void
    let moveWorkspace: (UUID, UUID, Int) -> Void
    let moveGroup: (UUID, Int) -> Void
    var keyboardSelect: (UUID) -> Void = { _ in }
    var keyboardFocusedKey: Key?
    var incomingWorkspace: WorkspaceDragItem?
    var dragActivityChanged: (SidebarDragKind?) -> Void = { _ in }
    var activateGroup: (UUID) -> Void = { _ in }
    var createWorkspace: (UUID) -> Void = { _ in }
    var rowSpacing: CGFloat = 5
    var content: (@MainActor (Key) -> AnyView)?

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = OutlineScrollView()
        scroll.coordinator = context.coordinator
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.contentView.drawsBackground = false
        let outline = Outline()
        outline.hostsStyledRows = content != nil
        outline.dragCoordinator = context.coordinator
        outline.autoresizingMask = [.width]
        outline.style = .plain
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.intercellSpacing = NSSize(width: 0, height: rowSpacing)
        outline.indentationPerLevel = content == nil ? 14 : 0
        outline.selectionHighlightStyle = content == nil ? .regular : .none
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("native-hierarchy"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.registerForDraggedTypes([Coordinator.type, .init(UTType.utf8PlainText.identifier)])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        outline.draggingDestinationFeedbackStyle = .gap
        outline.verticalMotionCanBeginDrag = true
        outline.allowsMultipleSelection = false
        outline.allowsTypeSelect = false
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.action = #selector(Coordinator.activateRow(_:))
        context.coordinator.latest = self
        context.coordinator.environment = context.environment
        context.coordinator.outline = outline
        scroll.documentView = outline
        context.coordinator.applyLatest()
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.latest = self
        context.coordinator.environment = context.environment
        if context.coordinator.source == nil { context.coordinator.applyLatest() }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width ?? 276
        (nsView.documentView as? NSOutlineView)?.tableColumns.first?.width = width
        let coordinator = context.coordinator
        if coordinator.width != width, coordinator.source == nil {
            coordinator.width = width
            coordinator.refreshHostedRows(remeasure: true)
            if let outline = nsView.documentView as? NSOutlineView {
                outline.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<outline.numberOfRows))
            }
        }
        return CGSize(width: width, height: contentHeight(using: coordinator))
    }

    private func contentHeight(using coordinator: Coordinator) -> CGFloat {
        let height = groups.reduce(CGFloat.zero) { total, group in
            total + coordinator.cachedHeight(for: .group(group.id)) + rowSpacing
                + (collapsedIDs.contains(group.id)
                    ? 0
                    : group.workspaces.reduce(CGFloat.zero) {
                        $0 + coordinator.cachedHeight(for: .workspace($1.id)) + rowSpacing
                    } + (content == nil ? 0 : coordinator.cachedHeight(for: .newWorkspace(group.id)) + rowSpacing))
        }
        return max(1, height)
    }

    final class OutlineScrollView: NSScrollView {
        weak var coordinator: Coordinator?

        override var intrinsicContentSize: NSSize {
            guard let coordinator, let latest = coordinator.latest else { return super.intrinsicContentSize }
            return NSSize(width: NSView.noIntrinsicMetric, height: latest.contentHeight(using: coordinator))
        }
    }

    final class Outline: NSOutlineView {
        private var lastHeaderClick: (id: UUID, timestamp: TimeInterval)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            guard hit != nil, let event = NSApp.currentEvent, event.type == .leftMouseDown,
                event.window === window, !event.modifierFlags.contains(.control)
            else { return hit }
            // AppKit can hit-test the same mouse down again after removing its row.
            if lastHeaderClick?.timestamp == event.timestamp { return hit }
            let row = self.row(at: convert(event.locationInWindow, from: nil))
            guard row >= 0, let node = item(atRow: row) as? Node, case let .group(id) = node.key else {
                lastHeaderClick = nil
                return hit
            }

            // A removed header can expose either a hosted close button or the outline's row action.
            // Keep the rest of that double-click out of both paths.
            if continuesRemovedHeaderClick(event) { return self }
            lastHeaderClick = (id, event.timestamp)
            return hit
        }

        override func mouseDown(with event: NSEvent) {
            guard !continuesRemovedHeaderClick(event) else { return }
            super.mouseDown(with: event)
        }

        private func continuesRemovedHeaderClick(_ event: NSEvent) -> Bool {
            guard event.clickCount > 1, !event.modifierFlags.contains(.control),
                let previous = lastHeaderClick, event.timestamp - previous.timestamp <= NSEvent.doubleClickInterval,
                let latest = dragCoordinator?.latest
            else { return false }
            return !latest.groups.contains { $0.id == previous.id }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { dragCoordinator?.revealKeyboardTarget() }
        }

        override func scrollToVisible(_ rect: NSRect) -> Bool {
            // The outer sidebar owns overflow; the inner clip only stabilizes drag gaps.
            if let document = enclosingScrollView?.superview {
                return document.scrollToVisible(convert(rect, to: document))
            }
            return super.scrollToVisible(rect)
        }

        var hostsStyledRows = false
        var dragCoordinator: Coordinator?
        override func frameOfOutlineCell(atRow row: Int) -> NSRect {
            hostsStyledRows ? .zero : super.frameOfOutlineCell(atRow: row)
        }
    }

    enum Key: Hashable {
        case group(UUID)
        case workspace(UUID)
        case newWorkspace(UUID)
        var payload: String {
            switch self {
            case let .group(id): "group:\(id.uuidString)"
            case let .workspace(id): "workspace:\(id.uuidString)"
            case let .newWorkspace(id): "new-workspace:\(id.uuidString)"
            }
        }
    }
    final class Node: NSObject {
        let key: Key
        var children: [Node] = []
        var title = ""
        var path = ""
        init(_ key: Key) { self.key = key }
        var isGroup: Bool { if case .group = key { true } else { false } }
        var displayText: String { isGroup ? title.uppercased() : "\(title)\n\(path)" }
    }

    final class HostedCell: NSTableCellView {
        let host: RowHost

        init(root: AnyView) {
            host = RowHost(rootView: root)
            super.init(frame: .zero)
            host.autoresizingMask = [.width, .height]
            addSubview(host)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() {
            super.layout()
            host.frame = bounds
        }
        static func routesPointerToContent(
            x pointerX: CGFloat, width: CGFloat, eventType: NSEvent.EventType?, modifiers: NSEvent.ModifierFlags
        )
            -> Bool
        {
            if eventType == .rightMouseDown || modifiers.contains(.control) { return true }
            return eventType != .leftMouseDown || pointerX >= width - 36
        }
    }

    final class HostedRow: NSTableRowView {
        override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
            var visited = Set<ObjectIdentifier>()
            func actions(in element: Any) -> [NSAccessibilityCustomAction] {
                guard let object = element as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { return [] }
                let actionsSelector = NSSelectorFromString("accessibilityCustomActions")
                let childrenSelector = NSSelectorFromString("accessibilityChildren")
                let own =
                    object.responds(to: actionsSelector)
                    ? object.perform(actionsSelector)?.takeUnretainedValue() as? [NSAccessibilityCustomAction] ?? [] : []
                let children =
                    object.responds(to: childrenSelector)
                    ? object.perform(childrenSelector)?.takeUnretainedValue() as? [Any] ?? [] : []
                let views = (object as? NSView)?.subviews ?? []
                return own + children.flatMap(actions) + views.flatMap(actions)
            }
            let result = subviews.flatMap(actions)
            return result.isEmpty ? super.accessibilityCustomActions() : result
        }
    }

    final class RowHost: NSHostingView<AnyView> {
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard
                HostedCell.routesPointerToContent(
                    x: point.x, width: bounds.width, eventType: NSApp.currentEvent?.type,
                    modifiers: NSApp.currentEvent?.modifierFlags ?? []
                )
            else { return nil }
            return super.hitTest(point)
        }
    }

}
