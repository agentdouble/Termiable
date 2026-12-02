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
        if let machine = notification.userInfo?["NSObject"] as? WorkspaceMachine {
            for space in document.spaces where space.connectionID == machine.id {
                outline.collapseItem(space, collapseChildren: true)
            }
            for project in document.projects where project.connectionID == machine.id {
                outline.collapseItem(project, collapseChildren: true)
            }
            return
        }
        guard let space = notification.userInfo?["NSObject"] as? WorkspaceSpace else { return }
        // Close every project as well, so reopening a space shows its contents folded.
        for project in document.projects where project.spaceID == space.id {
            outline.collapseItem(project, collapseChildren: true)
        }
    }
}
