import AppUI
import RemoteSSH
import AppKit

extension FileExplorerView {
    public func contextMenu() -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self; item.isEnabled = enabled
        }
        item("Ouvrir", #selector(openPinned), enabled: selectedNode?.entry.directory == false)
        item("Ouvrir sur le côté", #selector(openToSide), enabled: selectedNode?.entry.directory == false)
        menu.addItem(.separator())
        item("Nouveau fichier…", #selector(createFile)); item("Nouveau dossier…", #selector(createFolder))
        item("Renommer…", #selector(renameItem), enabled: selectedNode != nil && !roots.contains(where: { $0 === selectedNode }))
        item("Placer dans la corbeille", #selector(trashItem), enabled: selectedNode != nil && !roots.contains(where: { $0 === selectedNode }))
        menu.addItem(.separator())
        item("Copier le chemin", #selector(copyPath), enabled: selectedNode != nil)
        item("Afficher dans le Finder", #selector(reveal), enabled: filesystem.connection == nil && selectedNode != nil)
        item("Ouvrir dans l’application par défaut", #selector(openExternal), enabled: filesystem.connection == nil && selectedNode != nil)
        item("Actualiser", #selector(refreshAll))
        return menu
    }
    @objc public func openPinned() { openSelection(pinned: true) }
    @objc public func openToSide() {
        guard let node = selectedNode, !node.entry.directory else { return }
        open(node.entry.path, pinned: true) { [weak self] _ in self?.splitEditor() }
    }
    @objc public func copyPath() {
        guard let path = selectedNode?.entry.path else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string)
    }
    @objc public func reveal() { if let path = selectedNode?.entry.path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } }
    @objc public func openExternal() { if let path = selectedNode?.entry.path { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } }
    public var parentDirectory: String? {
        guard let entry = selectedNode?.entry else { return roots.first?.entry.path }
        return entry.directory ? entry.path : URL(fileURLWithPath: entry.path).deletingLastPathComponent().path
    }
    public func namePrompt(title: String, value: String = "", action: @escaping (String) -> Void) {
        let alert = NSAlert(); alert.messageText = title
        let field = NSTextField(string: value); field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        field.setAccessibilityLabel("Nom"); alert.accessoryView = field
        alert.addButton(withTitle: "OK"); alert.addCancelButton()
        alert.window.initialFirstResponder = field
        present(alert) { result in if result == .alertFirstButtonReturn { action(field.stringValue) } }
    }
    @objc public func createFile() { create(directory: false) }
    @objc public func createFolder() { create(directory: true) }
    public func create(directory: Bool) {
        guard let parent = parentDirectory else { return }
        namePrompt(title: directory ? "Nouveau dossier" : "Nouveau fichier") { [weak self] name in
            guard let self else { return }
            perform({ [filesystem] in try filesystem.create(in: parent, name: name, directory: directory) }) { [weak self] path in
                guard let self else { return }
                expandedPaths.insert(parent); refreshLoadedDirectories()
                if !directory { open(path, pinned: true) }
            }
        }
    }
    @objc public func renameItem(_ sender: Any?) {
        guard let node = selectedNode, !roots.contains(node) else { return }
        let entry = node.entry
        namePrompt(title: "Renommer", value: entry.name) { [weak self] name in
            guard let self else { return }
            do { try FileExplorerFileSystem.validateName(name) } catch { show(error); return }
            let destination = URL(fileURLWithPath: entry.path).deletingLastPathComponent().appendingPathComponent(name).path
            move(entry.path, to: destination)
        }
    }
    public func move(_ path: String, to destination: String) {
        perform({ [filesystem] in try filesystem.move(path, to: destination) }) { [weak self] _ in
            guard let self else { return }
            let prefix = path + "/"
            var remappedExpanded = Set<String>()
            for expanded in expandedPaths {
                if expanded == path || expanded.hasPrefix(prefix) {
                    remappedExpanded.insert(destination + expanded.dropFirst(path.count))
                } else {
                    remappedExpanded.insert(expanded)
                }
            }
            expandedPaths = remappedExpanded
            var updatedSelected = false
            var updatedSide = false
            for document in documents where document.path == path || document.path.hasPrefix(prefix) {
                let old = document.path
                document.path = destination + document.path.dropFirst(path.count)
                if document === selected { updatedSelected = true }
                if document === sideDocument { updatedSide = true }
                persistDraft(document)
                do { try recovery.remove(old) } catch { show(error) }
            }
            if updatedSelected { editor.refreshMetadata() }
            if updatedSide { secondary.refreshMetadata() }
            refreshLoadedDirectories(); updateTabs(); publishState()
        }
    }
    @objc public func trashItem(_ sender: Any?) {
        guard let node = selectedNode, !roots.contains(node) else { return }
        let path = node.entry.path
        let buffers = documents.filter { $0.path == path || $0.path.hasPrefix(path + "/") }
        guard !buffers.contains(where: \.dirty) else { show(RemoteFailure("Enregistrez ou fermez les fichiers modifiés avant de placer cet élément dans la corbeille.")); return }
        let alert = NSAlert(); alert.messageText = "Placer « \(node.entry.name) » dans la corbeille ?"
        alert.addButton(withTitle: "Placer dans la corbeille"); alert.addCancelButton()
        present(alert) { [weak self] result in
            guard result == .alertFirstButtonReturn, let self else { return }
            perform({ [filesystem] in try filesystem.trash(path) }) { [weak self] _ in
                guard let self else { return }
                buffers.filter { !$0.dirty }.forEach { self.remove($0) }
                if buffers.contains(where: \.dirty) { show(RemoteFailure("Le fichier est dans la corbeille. Les nouvelles modifications sont conservées dans l’éditeur et sa copie de récupération.")) }
                refreshLoadedDirectories()
            }
        }
    }
    public static let dragType = NSPasteboard.PasteboardType("com.agentdouble.mimpli.explorer-path")
    public func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? ExplorerNode, !roots.contains(node) else { return nil }
        let data = NSPasteboardItem(); data.setString(node.entry.path, forType: Self.dragType); return data
    }
    public func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard info.draggingSource as? NSOutlineView === outline, let node = item as? ExplorerNode, node.entry.directory,
              let path = info.draggingPasteboard.string(forType: Self.dragType), node.entry.path != path,
              !node.entry.path.hasPrefix(path + "/") else { return [] }
        outline.setDropItem(node, dropChildIndex: NSOutlineViewDropOnItemIndex); return .move
    }
    public func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let node = item as? ExplorerNode, let path = info.draggingPasteboard.string(forType: Self.dragType) else { return false }
        move(path, to: URL(fileURLWithPath: node.entry.path).appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent).path)
        return true
    }}
