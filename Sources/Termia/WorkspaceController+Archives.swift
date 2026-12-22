import AppKit

extension WorkspaceController {
    func archiveIsMoving(_ path: String, connectionID: UUID?) -> Bool {
        guard archiveOperations > 0 else { return false }
        let path = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        return document.archivedWorktrees.contains { entry in
            guard entry.connectionID == connectionID else { return false }
            return [entry.workspace.rootPath, entry.destination(under: worktreeArchive.root).path].contains { root in
                let root = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
                return path == root || path.hasPrefix(root + "/")
            }
        }
    }

    var worktreeArchive: WorktreeArchive {
        WorktreeArchive(root: store.url.deletingLastPathComponent().appendingPathComponent("Archives", isDirectory: true))
    }

    func configureWorktreeArchives() {
        let archives = detail.settingsPanel.archivesView
        archives.onRefresh = { [weak self] done in self?.refreshWorktreeArchives(completion: done) }
        archives.onEmpty = { [weak self] ids, done in self?.emptyWorktreeArchives(ids, completion: done) }
        archives.onOpenFolder = { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(at: worktreeArchive.root, withIntermediateDirectories: true)
                NSWorkspace.shared.open(worktreeArchive.root)
            } catch { showArchiveError(error) }
        }
    }

    func retainWorktreeArchives(_ records: [SessionRecord], project: WorkspaceProject?, in updated: inout WorkspaceDocument) {
        for record in records {
            guard let workspace = record.workspace else { continue }
            let connectionID = record.connectionID ?? (record.directory == nil ? project?.connectionID : nil)
            guard !updated.archivedWorktrees.contains(where: {
                $0.workspace.rootPath == workspace.rootPath && $0.connectionID == connectionID
            }) else { continue }
            let machine = updated.connections.first { $0.id == connectionID }?.name
            let name = [machine, project?.name, record.displayTitle].compactMap { $0 }.joined(separator: " / ")
            updated.archivedWorktrees.append(ArchivedWorktree(id: record.id, name: name, workspace: workspace,
                                                            connectionID: connectionID, archivedAt: Date()))
        }
    }

    private func archiveReferences() -> [ArchiveReference] {
        var references = document.projects.map { ArchiveReference(path: $0.path, connectionID: $0.connectionID) }
        for project in document.projects.map(Optional.some) + [nil] {
            for record in project?.sessions ?? document.sessions {
                let connectionID = record.connectionID ?? (record.directory == nil ? project?.connectionID : nil)
                references.append(ArchiveReference(path: record.workingDirectory(in: project), connectionID: connectionID))
                for pane in record.localTerminalState?.panes ?? [] {
                    references.append(ArchiveReference(path: pane.directory, connectionID: connectionID))
                }
            }
        }
        for run in runs.values {
            for pane in run.panes.values {
                if let path = run.connection == nil ? pane.terminal.workingDirectory : pane.savedDirectory {
                    references.append(ArchiveReference(path: path, connectionID: run.connection?.id))
                }
            }
        }
        return references
    }

    func refreshWorktreeArchives(for records: [SessionRecord]? = nil, completion: @escaping ([WorktreeArchiveInfo]) -> Void = { _ in }) {
        let roots = records.map { Set($0.compactMap { $0.workspace?.rootPath }) }
        let archive = worktreeArchive
        let entries = document.archivedWorktrees.filter { roots?.contains($0.workspace.rootPath) ?? true }
        guard !entries.isEmpty else { completion([]); return }
        let connections = document.connections, references = archiveReferences()
        archiveOperations += 1
        archiveQueue.async { [weak self] in
            let infos = entries.map { entry in
                archive.inspect(entry, references: references, connection: connections.first { $0.id == entry.connectionID })
            }
            DispatchQueue.main.async { [weak self] in
                self?.archiveOperations -= 1
                completion(infos)
            }
        }
    }

    func emptyWorktreeArchives(_ ids: [UUID], completion: @escaping (String?) -> Void) {
        guard canSave, !isShuttingDown, archiveOperations == 0 else {
            completion("Les archives sont occupées ou l’espace de travail est en lecture seule. Réessayez après l’opération en cours.")
            return
        }
        let entries = document.archivedWorktrees.filter { ids.contains($0.id) }
        let archive = worktreeArchive, references = archiveReferences(), connections = document.connections
        archiveOperations += 1
        archiveQueue.async { [weak self] in
            var removed = Set<UUID>(), errors: [String] = []
            for entry in entries {
                do {
                    try archive.remove(entry, references: references, connection: connections.first { $0.id == entry.connectionID })
                    removed.insert(entry.id)
                } catch { errors.append("\(entry.name): \(error.localizedDescription)") }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                archiveOperations -= 1
                var updated = document
                updated.archivedWorktrees.removeAll { removed.contains($0.id) }
                do { try store.save(updated); document = updated }
                catch { errors.append(error.localizedDescription) }
                completion(errors.isEmpty ? nil : errors.joined(separator: "\n"))
            }
        }
    }

    private func showArchiveError(_ error: Error) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Les archives n’ont pas pu être ouvertes"
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window)
    }
}
