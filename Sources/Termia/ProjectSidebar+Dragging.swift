import AppKit

extension ProjectSidebar {
    private static let dragType = NSPasteboard.PasteboardType("com.agentdouble.termish.sidebar-item")

    func configureDragging() {
        outline.registerForDraggedTypes([Self.dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let item = WorkspaceDragItem(item), let data = try? JSONEncoder().encode(item) else { return nil }
        let writer = NSPasteboardItem()
        writer.setData(data, forType: Self.dragType)
        return writer
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let drop = drop(info, item: item, index: index) else { return [] }
        let parent: AnyObject?
        switch drop.destination {
        case .root: parent = nil
        case .machine(let id): parent = (id == activeConnectionID) ? nil : machineNode(for: id)
        case .space(let id): parent = document.space(withID: id)
        case .project(let id): parent = document.projects.first { $0.id == id }
        }
        let visibleCount = outlineView.numberOfChildren(ofItem: parent)
        let clampedIndex = drop.childIndex < 0 ? drop.childIndex : min(drop.childIndex, visibleCount)
        outlineView.setDropItem(parent, dropChildIndex: clampedIndex)
        return .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        guard let drop = drop(info, item: item, index: index) else { return false }
        return onDrop?(drop) == true
    }

    private func container(for parent: Any?) -> WorkspaceContainer? {
        if parent == nil, let activeConnectionID {
            return .machine(activeConnectionID)
        }
        return WorkspaceContainer(parent)
    }

    private func drop(_ info: NSDraggingInfo, item: Any?, index: Int) -> WorkspaceDrop? {
        guard (info.draggingSource as? NSOutlineView) === outline,
              let data = info.draggingPasteboard.data(forType: Self.dragType),
              let dragged = try? JSONDecoder().decode(WorkspaceDragItem.self, from: data) else { return nil }
        var parent = item
        var childIndex = index
        if let session = item as? SessionRecord {
            parent = outline.parent(forItem: session)
            guard let container = container(for: parent),
                  let position = WorkspaceMove.children(in: container, of: document).firstIndex(where: { $0 === session }) else { return nil }
            childIndex = position + 1
        }
        guard let container = container(for: parent) else { return nil }
        if childIndex >= 0 {
            // Keep the insertion marker consistent with spaces, projects, then terminals.
            let children = WorkspaceMove.children(in: container, of: document).compactMap(WorkspaceDragItem.init)
            let lower = children.filter { $0.kind.order < dragged.kind.order }.count
            let upper = children.filter { $0.kind.order <= dragged.kind.order }.count
            childIndex = min(max(childIndex, lower), upper)
        }
        let drop = WorkspaceDrop(item: dragged, destination: container, childIndex: childIndex)
        return WorkspaceMove.canApply(drop, to: document) ? drop : nil
    }
}
