import AppKit

/// Creation, options and context menus of the project tree.
extension ProjectSidebar {
    @objc func createSession() { onCreateSession?() }

    @objc func openCreateMenu() {
        let anchor = createControl
        let y = anchor.isFlipped ? anchor.bounds.maxY + 4 : anchor.bounds.minY - 4
        let menu = creationMenu()
        menu.minimumWidth = anchor.bounds.width
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: anchor)
    }

    /// Everything the split button creates besides a session, scoped to the active machine.
    func creationMenu() -> NSMenu {
        let machine = activeConnectionID.flatMap { machineNode(for: $0) }
        let menu = makeMenu()
        let terminal = add("Nouveau terminal", #selector(createTerminal(_:)), to: menu, for: nil)
        if let shortcut = shortcut?(.newTerminal) {
            terminal.keyEquivalent = shortcut.key
            terminal.keyEquivalentModifierMask = shortcut.modifiers
        }
        menu.addItem(.separator())
        let project = addNewProjectItem(to: menu, in: machine)
        if let shortcut = shortcut?(.addProject) {
            project.keyEquivalent = shortcut.key
            project.keyEquivalentModifierMask = shortcut.modifiers
        }
        addExistingFolderItem(to: menu, in: machine)
        add("Nouvel espace…", #selector(createSpace(_:)), to: menu, for: machine)
        return menu
    }

    func showProjectMenu(in space: WorkspaceSpace, from row: NSView) {
        let menu = makeMenu()
        addNewProjectItem(to: menu, in: space)
        addExistingFolderItem(to: menu, in: space)
        popUp(menu, from: row)
    }

    func showMachineAddMenu(for machine: WorkspaceMachine, from row: NSView) {
        let menu = makeMenu()
        addNewProjectItem(to: menu, in: machine)
        addExistingFolderItem(to: menu, in: machine)
        add("Nouvel espace…", #selector(createSpace(_:)), to: menu, for: machine)
        popUp(menu, from: row)
    }

    func showOptions(for item: AnyObject, from row: NSView) {
        popUp(optionsMenu(for: item), from: row)
    }

    func optionsMenu(for item: AnyObject) -> NSMenu {
        let menu = makeMenu()
        configure(menu, for: item)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.appearance = NSApp.effectiveAppearance
        menu.autoenablesItems = false
        menu.removeAllItems()
        let row = outline.clickedRow
        if row >= 0, let item = outline.item(atRow: row) { configure(menu, for: item) }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = NSApp.effectiveAppearance
        return menu
    }

    private func popUp(_ menu: NSMenu, from row: NSView) {
        menu.popUp(positioning: nil, at: NSPoint(x: row.bounds.maxX - SidebarLayout.gutter, y: row.bounds.minY), in: row)
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, to menu: NSMenu, for item: AnyObject?) -> NSMenuItem {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = item
        return entry
    }

    @discardableResult
    private func addNewProjectItem(to menu: NSMenu, in container: AnyObject?) -> NSMenuItem {
        add("Nouveau projet…", #selector(createProject(_:)), to: menu, for: container)
    }

    private func addExistingFolderItem(to menu: NSMenu, in container: AnyObject?) {
        add("Ajouter un dossier existant…", #selector(attachProject(_:)), to: menu, for: container)
    }

    private func configure(_ menu: NSMenu, for item: Any) {
        switch item {
        case let machine as WorkspaceMachine:
            addNewProjectItem(to: menu, in: machine)
            addExistingFolderItem(to: menu, in: machine)
            add("Nouvel espace…", #selector(createSpace(_:)), to: menu, for: machine)
        case let space as WorkspaceSpace:
            addNewProjectItem(to: menu, in: space)
            addExistingFolderItem(to: menu, in: space)
            menu.addItem(.separator())
            add("Renommer…", #selector(renameSpace(_:)), to: menu, for: space)
            add(outline.isItemExpanded(space) ? "Replier l’espace" : "Déplier l’espace",
                #selector(toggleSpaceDisclosure(_:)), to: menu, for: space)
            menu.addItem(.separator())
            add("Retirer l’espace…", #selector(removeSpace(_:)), to: menu, for: space)
        case let record as SessionRecord:
            if let label = sessionActionLabel?(record) {
                add(label, #selector(performSessionAction(_:)), to: menu, for: record)
                menu.addItem(.separator())
            }
            if canOpenSessionInFinder?(record) == true {
                add("Ouvrir dans le Finder", #selector(openSessionInFinder(_:)), to: menu, for: record)
            }
            add("Supprimer la session…", #selector(deleteSession(_:)), to: menu, for: record)
        case let project as WorkspaceProject:
            add("Nouvelle session", #selector(newSession(_:)), to: menu, for: project)
            add("Nouvelle session isolée", #selector(newIsolatedSession(_:)), to: menu, for: project)
                .isEnabled = isPreparingWorktree?(project) != true
            menu.addItem(.separator())
            if let membership = ctoMembership?(project) {
                let entry = add(SidebarCTOControl.title(for: membership), #selector(toggleCTO(_:)), to: menu, for: project)
                entry.isEnabled = membership != .primary
                menu.addItem(.separator())
            }
            add("Renommer…", #selector(renameProject(_:)), to: menu, for: project)
            if let colorInfo = projectColorInfo?(project), onSelectProjectColor != nil {
                let colorItem = menu.addItem(withTitle: "Couleur du projet", action: nil, keyEquivalent: "")
                colorItem.image = colorInfo.effective.swatchImage(size: 10)
                colorItem.submenu = KanbanProjectColor.makeSelectionMenu(
                    title: "Couleur du projet",
                    selected: colorInfo.custom,
                    target: self,
                    action: #selector(selectProjectColor(_:)),
                    representedObject: { ProjectColorSelectionPayload(project: project, color: $0) }
                )
            }
            if project.connectionID == nil {
                add("Ouvrir dans le Finder", #selector(openProjectInFinder(_:)), to: menu, for: project)
            } else {
                add("Actualiser les sessions distantes", #selector(refreshRemoteSessions(_:)), to: menu, for: project)
            }
            menu.addItem(.separator())
            add("Archiver le projet", #selector(archiveProject(_:)), to: menu, for: project)
            add("Retirer le projet…", #selector(removeProject(_:)), to: menu, for: project)
        default: break
        }
    }

    /// A menu names a space, a machine, or nothing for the local root.
    private func destination(of sender: NSMenuItem) -> (space: WorkspaceSpace?, connection: SSHConnection?) {
        if let space = sender.representedObject as? WorkspaceSpace {
            return (space, document.connection(withID: space.connectionID))
        }
        return (nil, (sender.representedObject as? WorkspaceMachine)?.connection)
    }

    @objc private func createProject(_ sender: NSMenuItem) {
        let target = destination(of: sender)
        onAddProject?(target.space, target.connection)
    }

    @objc private func attachProject(_ sender: NSMenuItem) {
        let target = destination(of: sender)
        onAttachProject?(target.space, target.connection)
    }

    @objc private func createSpace(_ sender: NSMenuItem) { onNewSpace?(destination(of: sender).connection) }

    @objc private func createTerminal(_ sender: NSMenuItem) { onNewTerminal?() }

    @objc private func newSession(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onNewSession?(project) }
    }

    @objc private func newIsolatedSession(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onNewIsolatedSession?(project) }
    }

    @objc private func toggleCTO(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onToggleCTO?(project) }
    }

    @objc private func removeProject(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onRemoveProject?(project) }
    }

    @objc private func archiveProject(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onArchiveProject?(project) }
    }

    @objc private func refreshRemoteSessions(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onRefreshRemoteSessions?(project) }
    }

    @objc private func renameProject(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onRenameProject?(project) }
    }

    @objc private func selectProjectColor(_ sender: NSMenuItem) {
        if let payload = sender.representedObject as? ProjectColorSelectionPayload {
            onSelectProjectColor?(payload.project, payload.color)
        }
    }

    @objc private func renameSpace(_ sender: NSMenuItem) {
        if let space = sender.representedObject as? WorkspaceSpace { onRenameSpace?(space) }
    }

    @objc private func removeSpace(_ sender: NSMenuItem) {
        if let space = sender.representedObject as? WorkspaceSpace { onRemoveSpace?(space) }
    }

    @objc private func performSessionAction(_ sender: NSMenuItem) {
        if let record = sender.representedObject as? SessionRecord { onSessionAction?(record) }
    }

    @objc private func deleteSession(_ sender: NSMenuItem) {
        if let record = sender.representedObject as? SessionRecord { onDeleteSession?(record) }
    }

    @objc private func openSessionInFinder(_ sender: NSMenuItem) {
        if let record = sender.representedObject as? SessionRecord { onOpenSessionInFinder?(record) }
    }

    @objc private func openProjectInFinder(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? WorkspaceProject { onOpenProjectInFinder?(project) }
    }
}

private final class ProjectColorSelectionPayload: NSObject {
    let project: WorkspaceProject
    let color: KanbanProjectColor?

    init(project: WorkspaceProject, color: KanbanProjectColor?) {
        self.project = project
        self.color = color
    }
}
