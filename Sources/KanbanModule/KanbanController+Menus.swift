import AppUI
import AppKit

extension KanbanController {
    /// Everything about the board that does not deserve a permanent button.
    public func makeOptionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        if let project = selectedProject {
            addProjectItems(for: project, to: menu)
            menu.addItem(.separator())
        }
        let paused = pauseState.all
        menu.addItem(ActionMenuItem(paused ? "Reprendre SoftwareFactory" : "Mettre SoftwareFactory en pause") { [weak self] in
            self?.onToggleAllPause?(!paused, false)
            self?.announce(paused ? "SoftwareFactory reprend" : "SoftwareFactory est en pause")
        })
        if !paused, selectedProject == nil, !pauseState.projects.isEmpty {
            menu.addItem(ActionMenuItem("Reprendre tous les projets") { [weak self] in
                self?.onToggleAllPause?(false, true)
                self?.announce("Tous les projets reprennent")
            })
        }
        menu.addItem(.separator())
        let shown = showsRejected
        menu.addItem(ActionMenuItem(shown ? "Masquer les idées refusées" : "Afficher les idées refusées") { [weak self] in
            self?.setShowsRejected(!shown)
        })
        menu.addItem(ActionMenuItem("Vider les idées…", isEnabled: !cards(in: .ideas).isEmpty) { [weak self] in
            self?.confirmClearIdeas()
        })
        menu.addItem(.separator())
        if machineTarget.isRemote {
            menu.addItem(ActionMenuItem("Actualiser") { [weak self] in self?.onRefreshRemote?() })
        }
        menu.addItem(ActionMenuItem("Réglages SoftwareFactory") { [weak self] in
            self?.onOpenSFSettings?(self?.selectedProject?.name)
        })
        return menu
    }

    /// Context menu of a project in the sidebar list.
    public func makeProjectMenu(for projectID: UUID) -> NSMenu? {
        guard let project = projects.first(where: { $0.id == projectID }) else { return nil }
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        addProjectItems(for: project, to: menu)
        return menu
    }

    private func addProjectItems(for project: KanbanProjectOption, to menu: NSMenu) {
        let paused = pauseState.isProjectPaused(name: project.name, path: project.path)
        menu.addItem(ActionMenuItem(paused ? "Reprendre \(project.name)" : "Mettre \(project.name) en pause") { [weak self] in
            self?.onToggleProjectPause?(project.name, project.path, !paused)
            self?.announce(paused ? "\(project.name) reprend" : "\(project.name) est en pause")
        })
        let key = KanbanProjectPaletteResolver.projectKey(forPath: project.path)
        let color = menu.addItem(withTitle: "Couleur du projet", action: nil, keyEquivalent: "")
        color.image = colorResolver.color(for: project).swatchImage(size: 10)
        color.submenu = KanbanProjectColor.makeSelectionMenu(
            title: "Couleur du projet",
            selected: colorResolver.customColor(forKey: key),
            target: self,
            action: #selector(selectProjectColor(_:)),
            representedObject: { ProjectColorChoice(key: key, color: $0) }
        )
    }

    @objc private func selectProjectColor(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? ProjectColorChoice else { return }
        onSelectProjectColor?(choice.key, choice.color)
    }
}

private final class ProjectColorChoice: NSObject {
    let key: String
    let color: KanbanProjectColor?

    init(key: String, color: KanbanProjectColor?) {
        self.key = key
        self.color = color
    }
}
