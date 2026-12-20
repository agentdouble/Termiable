import Foundation
import KanbanModule
import SpacesModule

extension KanbanStore {
    static func defaultURL(for workspaceStore: WorkspaceStore) -> URL {
        defaultURL(workspaceFileURL: workspaceStore.url, standardWorkspaceFileURL: WorkspaceStore().url)
    }
}

/// Encapsulates local/remote Kanban and SoftwareFactory synchronization state and timers,
/// separating board & daemon orchestration state from `WorkspaceController`.
final class KanbanFactoryWorkspaceState {
    let kanbanStore: KanbanStore
    let kanbanWatcher = KanbanWatcher()
    var kanbanDocument = KanbanBoardDocument()
    var kanbanLastRawData: Data?
    var kanbanRetryWork: DispatchWorkItem?
    var remoteKanbanBridge = RemoteKanbanBridge.shared
    var kanbanTarget: KanbanMachineTarget = .local
    var remoteKanbanDocument = KanbanBoardDocument()
    var remoteKanbanProjects: [RemoteKanbanProject] = []
    var remoteKanbanFingerprint: String?
    var remoteKanbanPollTimer: Timer?
    var remoteKanbanGeneration = 0
    var remoteKanbanInFlight = false
    var remoteKanbanPendingPoll = false
    var kanbanViewVisible = false
    var sfPollTimer: Timer?
    var sfViewVisible = false

    init(kanbanStore: KanbanStore) {
        self.kanbanStore = kanbanStore
    }
}

extension WorkspaceController {
    var kanbanStore: KanbanStore { kanbanFactoryState.kanbanStore }
    var kanbanWatcher: KanbanWatcher { kanbanFactoryState.kanbanWatcher }
    var kanbanDocument: KanbanBoardDocument {
        get { kanbanFactoryState.kanbanDocument }
        set { kanbanFactoryState.kanbanDocument = newValue }
    }
    var kanbanLastRawData: Data? {
        get { kanbanFactoryState.kanbanLastRawData }
        set { kanbanFactoryState.kanbanLastRawData = newValue }
    }
    var kanbanRetryWork: DispatchWorkItem? {
        get { kanbanFactoryState.kanbanRetryWork }
        set { kanbanFactoryState.kanbanRetryWork = newValue }
    }
    var remoteKanbanBridge: RemoteKanbanBridge {
        get { kanbanFactoryState.remoteKanbanBridge }
        set { kanbanFactoryState.remoteKanbanBridge = newValue }
    }
    var kanbanTarget: KanbanMachineTarget {
        get { kanbanFactoryState.kanbanTarget }
        set { kanbanFactoryState.kanbanTarget = newValue }
    }
    var remoteKanbanDocument: KanbanBoardDocument {
        get { kanbanFactoryState.remoteKanbanDocument }
        set { kanbanFactoryState.remoteKanbanDocument = newValue }
    }
    var remoteKanbanProjects: [RemoteKanbanProject] {
        get { kanbanFactoryState.remoteKanbanProjects }
        set { kanbanFactoryState.remoteKanbanProjects = newValue }
    }
    var remoteKanbanFingerprint: String? {
        get { kanbanFactoryState.remoteKanbanFingerprint }
        set { kanbanFactoryState.remoteKanbanFingerprint = newValue }
    }
    var remoteKanbanPollTimer: Timer? {
        get { kanbanFactoryState.remoteKanbanPollTimer }
        set { kanbanFactoryState.remoteKanbanPollTimer = newValue }
    }
    var remoteKanbanGeneration: Int {
        get { kanbanFactoryState.remoteKanbanGeneration }
        set { kanbanFactoryState.remoteKanbanGeneration = newValue }
    }
    var remoteKanbanInFlight: Bool {
        get { kanbanFactoryState.remoteKanbanInFlight }
        set { kanbanFactoryState.remoteKanbanInFlight = newValue }
    }
    var remoteKanbanPendingPoll: Bool {
        get { kanbanFactoryState.remoteKanbanPendingPoll }
        set { kanbanFactoryState.remoteKanbanPendingPoll = newValue }
    }
    var kanbanViewVisible: Bool {
        get { kanbanFactoryState.kanbanViewVisible }
        set { kanbanFactoryState.kanbanViewVisible = newValue }
    }
    var sfPollTimer: Timer? {
        get { kanbanFactoryState.sfPollTimer }
        set { kanbanFactoryState.sfPollTimer = newValue }
    }
    var sfViewVisible: Bool {
        get { kanbanFactoryState.sfViewVisible }
        set { kanbanFactoryState.sfViewVisible = newValue }
    }
}
