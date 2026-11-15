import AppKit

/// Native title-bar accessory stays reachable when the sidebar is collapsed.
final class WorkspaceSidebarControl: NSTitlebarAccessoryViewController {
    private weak var workspace: WorkspaceController?
    let button = NSButton()

    init(workspace: WorkspaceController) {
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .left
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 36, height: 28))
        button.frame = NSRect(x: 4, y: 2, width: 28, height: 24)
        button.isBordered = false
        button.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)
        button.imageScaling = .scaleProportionallyDown
        button.target = self
        button.action = #selector(toggle)
        view.addSubview(button)
        refresh()
    }

    private func refresh() {
        let collapsed = workspace?.splitViewItems.first?.isCollapsed == true
        let label = collapsed ? "Afficher la barre latérale" : "Masquer la barre latérale"
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }
    @objc private func toggle() {
        guard let workspace, let item = workspace.splitViewItems.first else { return }
        item.isCollapsed.toggle()
        workspace.settings.sidebarCollapsed = item.isCollapsed
        refresh()
    }
}
