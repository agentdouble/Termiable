import AppKit

/// The sidebar's width belongs to the user: only the handle changes it, and it is kept across launches.
extension WorkspaceController {
    func configureSidebarWidth() {
        let handle = sidebarHandle
        handle.currentWidth = { [weak self] in self?.sidebar.view.frame.width ?? 0 }
        handle.onResize = { [weak self] in self?.dragSidebar(to: $0) }
        handle.onEnd = { [weak self] in self?.saveSidebarWidth() }
        handle.onReset = { [weak self] in
            guard let self else { return }
            sidebarWidth.constant = SidebarLayout.defaultWidth
            saveSidebarWidth()
        }
        // Holds against the detail pane, yet gives way to its minimum and to the window, which it must never resize.
        sidebarWidth.priority = NSLayoutConstraint.Priority(400)
        sidebarWidth.constant = settings.sidebarWidth
        sidebarWidth.isActive = true

        handle.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(handle, positioned: .above, relativeTo: splitView)
        NSLayoutConstraint.activate([
            // A folded sidebar leaves the hierarchy: follow the other side of the line.
            handle.centerXAnchor.constraint(equalTo: detail.view.leadingAnchor, constant: -splitView.dividerThickness / 2),
            handle.widthAnchor.constraint(equalToConstant: SidebarResizeHandle.thickness),
            // The top band moves the window and holds the tabs.
            handle.topAnchor.constraint(equalTo: view.topAnchor, constant: WorkspaceHeader.bandHeight),
            handle.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// Dragging far below the minimum folds the sidebar; coming back reopens it.
    private func dragSidebar(to width: CGFloat) {
        guard let item = sidebarSplitItem else { return }
        let folds = width < SidebarLayout.minimumWidth / 2
        if item.isCollapsed != folds { item.isCollapsed = folds }
        guard !folds else { return }
        let available = splitView.bounds.width - WorkspaceRail.width - 2 * splitView.dividerThickness - Self.minimumDetailWidth
        let limit = max(SidebarLayout.minimumWidth, min(SidebarLayout.maximumWidth, available))
        sidebarWidth.constant = min(max(width.rounded(), SidebarLayout.minimumWidth), limit)
    }

    private func saveSidebarWidth() {
        if settings.sidebarWidth != sidebarWidth.constant { settings.sidebarWidth = sidebarWidth.constant }
    }
}
