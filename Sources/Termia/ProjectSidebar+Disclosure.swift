import AppKit

extension ProjectSidebar {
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
            outline.collapseItem(project, collapseChildren: true)
        }
    }
}
