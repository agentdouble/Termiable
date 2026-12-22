import AppKit

extension WorkspaceController {
    func publishRemoteSession(_ run: WorkspaceSession) {
        guard let connection = run.connection else { return }
        let id = run.record.id
        do {
            let data = try RemoteSessionCatalog.encode(run.record, projectPath: run.record.remoteProjectPath ?? run.workingDirectory)
            remoteQueue.async {
                do { try RemoteSessionCatalog.publish(connection, id: id, data: data) }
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
    func endRemoteSessions(_ records: [SessionRecord], in project: WorkspaceProject?, then done: @escaping () -> Void) -> Bool {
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
        remoteQueue.async { [weak self] in
            let result = Result { for (connection, ids, id) in targets {
                try RemoteExecution.terminate(connection, panes: ids)
                try RemoteSessionCatalog.remove(connection, id: id)
            } }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                endingRemotePanes.subtract(ids)
                do { try result.get(); done() }
                catch { showError("Les sessions distantes n’ont pas pu être arrêtées", error) }
            }
        }
        return true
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
