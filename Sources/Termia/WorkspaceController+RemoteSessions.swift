import AppKit

extension WorkspaceController {
    func publishRemoteSession(_ run: WorkspaceSession) {
        guard let connection = run.connection else { return }
        let id = run.record.id
        let handler = publishRemoteSessionHandler
        do {
            let data = try RemoteSessionCatalog.encode(run.record, projectPath: run.record.remoteProjectPath ?? run.workingDirectory)
            remoteQueue.async {
                do { try handler(connection, id, data) }
                catch { NSLog("Mimpli couldn’t publish its remote session: %@", error.localizedDescription) }
            }
        } catch { NSLog("Mimpli couldn’t encode its remote session: %@", error.localizedDescription) }
    }

    func refreshRemoteSessions(_ project: WorkspaceProject) {
        guard let connection = document.connections.first(where: { $0.id == project.connectionID }) else { return }
        let path = project.path
        remoteQueue.async { [weak self] in
            let result = Result { try RemoteSessionCatalog.sessions(connection, projectPath: path) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !isShuttingDown, document.projects.contains(where: { $0 === project }) else { return }
                do {
                    let records = try result.get()
                    let existing = Set((document.sessions + document.projects.flatMap(\.sessions)).map(\.id))
                    let additions = records.filter { !existing.contains($0.id) }
                    for record in additions {
                        record.connectionID = connection.id
                        record.spaceID = nil
                        record.remoteProjectPath = path
                        _ = record.clearAgentMetadata()
                    }
                    project.sessions += additions
                    do { try store.save(document) }
                    catch { project.sessions.removeAll { item in additions.contains { $0 === item } }; throw error }
                    updateSidebar(selecting: sidebar.selection as AnyObject?, expanding: project)
                    render()
                } catch { showError("Les sessions distantes n’ont pas pu être actualisées", error) }
            }
        }
    }

    /// Removing a remote item ends its remote processes. Quitting or Disconnect only detaches.
    /// If the remote host is unreachable, offers to detach and remove the item locally without
    /// leaving the user permanently blocked.
    func endRemoteSessions(
        _ records: [SessionRecord],
        in project: WorkspaceProject?,
        then done: @escaping (_ detachedOffline: Bool) -> Void
    ) -> Bool {
        let targets: [(SSHConnection, [UUID], UUID)] = records.compactMap { record in
            let id = record.connectionID ?? (record.directory == nil ? project?.connectionID : nil)
            guard let connection = document.connections.first(where: { $0.id == id }) else { return nil }
            let ids = runs[record.id].map { Array($0.panes.keys) }
                ?? record.remoteTabs.map { $0.flatMap { $0.layout.paneIDs } } ?? [record.id]
            return (connection, ids, record.id)
        }
        guard !targets.isEmpty else { return false }
        let ids = Set(targets.flatMap(\.1))
        guard endingRemotePanes.isDisjoint(with: ids) else { return true }
        endingRemotePanes.formUnion(ids)
        let terminator = terminateRemoteSessionHandler
        remoteQueue.async { [weak self] in
            let result = Result { for (connection, ids, id) in targets {
                try terminator(connection, ids, id)
            } }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                endingRemotePanes.subtract(ids)
                do {
                    try result.get()
                    done(false)
                } catch {
                    self.offerLocalRemovalAfterRemoteStopFailure(error) {
                        done(true)
                    }
                }
            }
        }
        return true
    }

    private func offerLocalRemovalAfterRemoteStopFailure(_ error: Error, onForceLocal: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Les sessions distantes n’ont pas pu être arrêtées"
        alert.informativeText = "\(error.localizedDescription)\n\nVous pouvez tout de même retirer cet élément de \(AppIdentity.displayName) sans arrêter ses processus ni modifier de fichiers sur la machine distante."
        let force = alert.addButton(withTitle: "Retirer quand même")
        force.hasDestructiveAction = true
        force.keyEquivalent = ""
        alert.addCancelButton()
        if let window = view.window, window.attachedSheet == nil {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { onForceLocal() }
            }
        } else {
            if alert.runModal() == .alertFirstButtonReturn { onForceLocal() }
        }
    }

    func endRemotePanes(_ connection: SSHConnection, ids: [UUID], then done: @escaping () -> Void) {
        guard endingRemotePanes.isDisjoint(with: ids) else { return }
        endingRemotePanes.formUnion(ids)
        remoteQueue.async { [weak self] in
            let result = Result { try RemoteExecution.terminate(connection, panes: ids) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                endingRemotePanes.subtract(ids)
                do { try result.get(); done() }
                catch { showError("Le terminal distant n’a pas pu être fermé", error) }
            }
        }
    }
}
