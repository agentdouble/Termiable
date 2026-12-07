import AppKit

extension ProjectSidebar {
    @objc func toggleMachineDisclosure(_ sender: NSMenuItem) {
        guard let machine = sender.representedObject as? WorkspaceMachine else { return }
        if outline.isItemExpanded(machine) {
            outline.collapseItem(machine)
        } else {
            outline.expandItem(machine)
        }
    }

    @objc func toggleSpaceDisclosure(_ sender: NSMenuItem) {
        guard let space = sender.representedObject as? WorkspaceSpace else { return }
        if outline.isItemExpanded(space) {
            outline.collapseItem(space)
        } else {
            outline.expandItem(space)
        }
    }

    func outlineViewItemWillCollapse(_ notification: Notification) {
        guard let space = notification.userInfo?["NSObject"] as? WorkspaceSpace else { return }
        // Close every project as well, so reopening a space shows its contents folded.
        for project in document.projects where project.spaceID == space.id {
            collapsedItemIDs.insert(project.id)
            outline.collapseItem(project, collapseChildren: true)
        }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isUpdating else { return }
        if let space = notification.userInfo?["NSObject"] as? WorkspaceSpace {
            collapsedItemIDs.insert(space.id)
        } else if let project = notification.userInfo?["NSObject"] as? WorkspaceProject {
            collapsedItemIDs.insert(project.id)
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isUpdating else { return }
        if let space = notification.userInfo?["NSObject"] as? WorkspaceSpace {
            collapsedItemIDs.remove(space.id)
        } else if let project = notification.userInfo?["NSObject"] as? WorkspaceProject {
            collapsedItemIDs.remove(project.id)
        }
    }
}
