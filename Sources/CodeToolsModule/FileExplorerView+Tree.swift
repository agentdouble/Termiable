import AppUI
import RemoteSSH
import AppKit

extension FileExplorerView {
    public func refreshRoots() {
        let paths = directories?() ?? []
        guard !rootRequest, !paths.isEmpty else { return }
        if filesystem.connection == nil { setRoots(paths); return }
        rootRequest = true
        let ids = remotePaneIDs?() ?? []
        queue.async { [weak self, filesystem] in
            let result = Result { try filesystem.remoteDirectories(panes: ids, fallback: paths[0]) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }; rootRequest = false
                switch result {
                case .success(let paths): setRoots(paths)
                case .failure(let error): show(error); if roots.isEmpty { setRoots(paths) }
                }
            }
        }
    }
    public func setRoots(_ paths: [String]) {
        var unique: [String] = []
        for path in paths where !unique.contains(path) { unique.append(path) }
        guard unique != roots.map({ $0.entry.path }) else { return }
        roots = unique.map { path in
            roots.first { $0.entry.path == path } ?? ExplorerNode(ExplorerEntry(path: path,
                name: URL(fileURLWithPath: path).lastPathComponent, directory: true))
        }
        outline.reloadData()
        for root in roots {
            outline.expandItem(root)
            if root.children != nil {
                restoreExpansion(root)
            } else {
                load(root)
            }
        }
    }

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? ExplorerNode else { return roots.count }
        if node.children == nil { load(node) }
        return node.children?.count ?? 0
    }
    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? ExplorerNode)?.children?[index] ?? roots[index]
    }
    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? ExplorerNode)?.entry.directory == true }
    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? ExplorerNode else { return nil }
        let cell = NSTableCellView()
        let icon = NSImageView()
        icon.image = Self.icon(node.entry)
        let label = WorkspaceTheme.label(node.entry.name, size: 13, weight: roots.contains(node) ? .semibold : .regular)
        label.lineBreakMode = .byTruncatingMiddle
        cell.imageView = icon; cell.textField = label
        for view in [icon, label] { view.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6), label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.toolTip = node.entry.path
        cell.setAccessibilityLabel(node.entry.name)
        return cell
    }
    public static func icon(_ entry: ExplorerEntry) -> NSImage? {
        let symbol: String
        let color: NSColor
        if entry.directory { symbol = "folder"; color = .systemBlue }
        else {
            switch URL(fileURLWithPath: entry.path).pathExtension.lowercased() {
            case "swift": symbol = "swift"; color = .systemOrange
            case "json", "yaml", "yml", "toml": symbol = "curlybraces"; color = .systemYellow
            case "js", "jsx", "ts", "tsx", "py", "go", "rs", "html", "css", "sh": symbol = "chevron.left.forwardslash.chevron.right"; color = .systemGreen
            case "png", "jpg", "jpeg", "gif", "heic", "webp", "svg": symbol = "photo"; color = .systemPurple
            default: symbol = "doc.text"; color = WorkspaceTheme.muted
            }
        }
        return WorkspaceTheme.symbol(symbol, size: 14, color: color)
    }
    public func outlineViewItemDidExpand(_ notification: Notification) {
        if let node = notification.userInfo?["NSObject"] as? ExplorerNode { expandedPaths.insert(node.entry.path); load(node); publishState() }
    }
    public func outlineViewItemDidCollapse(_ notification: Notification) {
        if let node = notification.userInfo?["NSObject"] as? ExplorerNode { expandedPaths.remove(node.entry.path); publishState() }
    }
    public func load(_ node: ExplorerNode, refresh: Bool = false) {
        guard node.entry.directory, !node.loading, refresh || node.children == nil else { return }
        node.loading = true
        queue.async { [weak self, filesystem, weak node] in
            guard let node else { return }
            let result = Result { try filesystem.list(node.entry.path) }
            DispatchQueue.main.async { [weak self, weak node] in
                guard let node else { return }
                self?.applyListing(result, to: node, refresh: refresh)
            }
        }
    }
    private func applyListing(_ result: Result<[ExplorerEntry], Error>, to node: ExplorerNode, refresh: Bool) {
        node.loading = false
        switch result {
        case .success(let entries):
            if let children = node.children, entries.elementsEqual(children, by: { $0 == $1.entry }) { return }
            let previous = Dictionary((node.children ?? []).map { ($0.entry, $0) }, uniquingKeysWith: { first, _ in first })
            node.children = entries.map { previous[$0] ?? ExplorerNode($0) }
            let selection = selectedNode?.entry.path
            outline.reloadItem(node, reloadChildren: true)
            restoreExpansion(node)
            if let selection { selectInTree(selection) }
            message.stringValue = ""
        case .failure(let error):
            if !refresh { node.children = []; outline.reloadItem(node, reloadChildren: true) }
            show(error)
        }
    }
    public func restoreExpansion(_ node: ExplorerNode) {
        for child in node.children ?? [] where expandedPaths.contains(child.entry.path) {
            outline.expandItem(child); load(child); restoreExpansion(child)
        }
    }
    public func refreshLoadedDirectories() {
        var pending: [(path: String, complete: (Result<[ExplorerEntry], Error>) -> Void)] = []
        func visit(_ node: ExplorerNode) {
            if filesystem.connection == nil {
                load(node, refresh: true)
            } else if node.entry.directory, !node.loading {
                node.loading = true
                pending.append((node.entry.path, { [weak self, weak node] result in
                    guard let node else { return }
                    self?.applyListing(result, to: node, refresh: true)
                }))
            }
            for child in node.children ?? [] where outline.isItemExpanded(child) { visit(child) }
        }
        for root in roots { visit(root) }
        guard !pending.isEmpty else { return }
        queue.async { [filesystem, pending] in
            let batchSize = 16
            for start in stride(from: 0, to: pending.count, by: batchSize) {
                let batch = pending[start..<min(start + batchSize, pending.count)]
                let result = Result { try filesystem.listDirectories(batch.map(\.path)) }
                DispatchQueue.main.async {
                    switch result {
                    case .success(let listings):
                        for (request, listing) in zip(batch, listings) { request.complete(listing) }
                    case .failure(let error):
                        for request in batch { request.complete(.failure(error)) }
                    }
                }
            }
        }
    }
    @objc public func refreshAll() {
        refreshRoots(); refreshLoadedDirectories()
        if let selected, !selected.dirty {
            perform({ [filesystem] in try filesystem.read(selected.path) }) { [weak self] file in
                guard let self, !selected.dirty,
                      let index = documents.firstIndex(where: { $0 === selected }) else { return }
                if selected.original != file.data {
                    let replacement = ExplorerDocument(path: selected.path, file: file, preview: selected.preview)
                    documents[index] = replacement
                    if sideDocument === selected {
                        sideDocument = replacement
                        secondary.show(replacement)
                    }
                    if self.selected === selected {
                        select(replacement)
                    } else {
                        updateTabs()
                    }
                }
            }
        }
    }
    @objc public func collapseAll() {
        expandedPaths.removeAll(); outline.collapseItem(nil, collapseChildren: true); publishState()
    }
    public var selectedNode: ExplorerNode? { outline.item(atRow: outline.selectedRow) as? ExplorerNode }
    @objc public func clicked() { openSelection(pinned: false) }
    @objc public func doubleClicked() { openSelection(pinned: true) }
    public func openSelection(pinned: Bool) {
        guard let node = selectedNode else { return }
        if node.entry.directory {
            if pinned {
                if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
            }
        } else { open(node.entry.path, pinned: pinned) }
    }

}
