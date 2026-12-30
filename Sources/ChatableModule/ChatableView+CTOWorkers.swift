import AgentsCore
import AppKit
import AppUI
import RemoteSSH

// MARK: - CTO Workers: active bar, closed list, inspector

extension ChatableView {
    func machineAccentColor(for worker: CTOWorkerRecord) -> NSColor {
        WorkspaceMachineAccent.color(
            forConnectionID: worker.connectionID,
            name: worker.connectionName,
            in: availableConnectionsProvider?() ?? []
        )
    }

    public func refreshWorkerMachineColors() {
        activeWorkersBar.refreshMachineColors()
        inlineMenu.refreshAppearance()
        for (workerID, cards) in activeWorkerCardRows {
            guard let worker = ctoManager?.worker(id: workerID) else { continue }
            let color = machineAccentColor(for: worker)
            for card in cards {
                card.update(worker: worker, machineColor: color)
            }
        }
    }

    func configureActiveWorkersBar() {
        activeWorkersBar.machineColor = { [weak self] worker in
            self?.machineAccentColor(for: worker) ?? WorkspaceMachineAccent.color(
                forConnectionID: worker.connectionID,
                name: worker.connectionName,
                in: []
            )
        }
        activeWorkersBar.onSelect = { [weak self] in self?.presentWorkerInspector(for: $0, relativeTo: $1) }
        activeWorkersBar.onStop = { [weak self] id in _ = try? self?.ctoStopWorker(id: id) }
        activeWorkersBar.onRelaunch = { [weak self] in self?.relaunchFromInterface($0) }
        activeWorkersBar.onClose = { [weak self] id in _ = try? self?.ctoCloseWorker(id: id) }
    }

    /// The bar only holds open workers; closed ones are a count in the header.
    func syncWorkerViews(_ workers: [CTOWorkerRecord]) {
        activeWorkersBar.update(workers: workers)
        let closedCount = workers.filter(.closed).count
        closedWorkersButton.title = "Terminés (\(closedCount))"
        closedWorkersButton.isHidden = closedCount == 0
        if closedCount == 0 {
            activeClosedWorkersPopover?.close()
        } else {
            (activeClosedWorkersPopover?.contentViewController as? CTOClosedWorkersController)?.update(workers: workers)
        }
    }

    @objc func closedWorkersTapped() {
        activeClosedWorkersPopover?.close()
        let controller = CTOClosedWorkersController(workers: ctoListWorkers())
        controller.machineColor = { [weak self] worker in
            self?.machineAccentColor(for: worker) ?? WorkspaceMachineAccent.color(
                forConnectionID: worker.connectionID,
                name: worker.connectionName,
                in: []
            )
        }
        controller.onSelect = { [weak self] worker in
            guard let self else { return }
            activeClosedWorkersPopover?.close()
            presentWorkerInspector(for: worker, relativeTo: closedWorkersButton)
        }
        controller.onRelaunch = { [weak self] id in
            self?.activeClosedWorkersPopover?.close()
            self?.relaunchFromInterface(id)
        }
        controller.onRemove = { [weak self] id in try? self?.ctoRemoveWorker(id: id) }
        controller.onRemoveAll = { [weak self] in self?.ctoRemoveClosedWorkers() }
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.show(relativeTo: closedWorkersButton.bounds, of: closedWorkersButton, preferredEdge: .minY)
        activeClosedWorkersPopover = popover
    }

    func presentWorkerInspector(for worker: CTOWorkerRecord, relativeTo anchor: NSView) {
        activeWorkerPopover?.close()
        let controller = CTOWorkerInspectorController(worker: worker)
        controller.onStop = { [weak self] id in _ = try? self?.ctoStopWorker(id: id) }
        controller.onRelaunch = { [weak self] id, followUp in
            self?.activeWorkerPopover?.close()
            self?.relaunchFromInterface(id, followUp: followUp)
        }
        controller.onClose = { [weak self] id in
            self?.activeWorkerPopover?.close()
            _ = try? self?.ctoCloseWorker(id: id)
        }
        controller.onOpenInChatable = { [weak self] latest in
            self?.activeWorkerPopover?.close()
            self?.onOpenWorkerInChatable?(latest)
        }
        controller.onOpenInTerminal = { [weak self] latest in
            self?.activeWorkerPopover?.close()
            self?.onOpenWorkerInTerminal?(latest)
        }
        controller.onRemove = { [weak self] id in
            self?.activeWorkerPopover?.close()
            try? self?.ctoRemoveWorker(id: id)
        }
        controller.onOpenURL = { [weak self] url in
            self?.openLinkURL(url)
        }
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.contentSize = CTOWorkerInspectorController.size
        let delegate = CTOWorkerPopoverCloseDelegate { [weak self] in
            guard let self else { return }
            if self.activeWorkerPopover === popover {
                self.activeWorkerPopover = nil
                self.activeWorkerInspector = nil
                self.workerPopoverDelegate = nil
                if self.focusedWorkerID != nil {
                    self.focusedWorkerID = nil
                    self.onWorkersChanged?(self.ctoListWorkers())
                }
            }
        }
        popover.delegate = delegate
        // Anchored to the tab, not to the card: the card leaves the bar when its worker finishes.
        popover.show(relativeTo: convert(anchor.bounds, from: anchor), of: self, preferredEdge: .minY)
        activeWorkerPopover = popover
        activeWorkerInspector = controller
        workerPopoverDelegate = delegate
        focusedWorkerID = worker.id
    }

    /// Scrolls the CTO view to `id`'s worker card and opens its inspector when mounted in a window.
    @discardableResult
    public func focusWorkerCard(id: UUID) -> Bool {
        guard let worker = ctoManager?.worker(id: id) else { return false }
        focusedWorkerID = id
        renderWorkerCard(id: id)
        layoutSubtreeIfNeeded()
        let activeCard = activeWorkersBar.cards.first(where: { $0.worker.id == id })
        if let activeCard {
            activeCard.scrollToVisible(activeCard.bounds)
        }
        let inlineCard = activeWorkerCardRows[id]?.last
        if let inlineCard {
            transcriptView.reveal(inlineCard)
        }
        let anchor: NSView? = activeCard ?? inlineCard ?? (worker.lifecycle == .closed ? closedWorkersButton : nil)
        if let anchor, window != nil {
            presentWorkerInspector(for: worker, relativeTo: anchor)
        }
        return true
    }

    func openLinkURL(_ url: URL) {
        if let onOpenURL {
            onOpenURL(url)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    private func relaunchFromInterface(_ id: UUID, followUp: String = "") {
        do {
            try ctoRelaunchWorker(id: id, followUp: followUp)
        } catch {
            guard let window else { return }
            NSAlert(error: error).beginSheetModal(for: window)
        }
    }
}

struct WorkerSidebarSignature: Equatable {
    let id: UUID
    let name: String
    let agent: SessionAgent
    let status: CTOWorkerStatus
    let lifecycle: CTOWorkerLifecycle
    let directory: String
    let relativePath: String
    let targetID: UUID?
    let connectionID: UUID?
    let connectionName: String?

    static func open(from workers: [CTOWorkerRecord]) -> [WorkerSidebarSignature] {
        workers.open.map {
            WorkerSidebarSignature(
                id: $0.id,
                name: $0.name,
                agent: $0.agent,
                status: $0.status,
                lifecycle: $0.lifecycle,
                directory: $0.directory,
                relativePath: $0.relativePath,
                targetID: $0.targetID,
                connectionID: $0.connectionID,
                connectionName: $0.connectionName
            )
        }
    }
}

private final class CTOWorkerPopoverCloseDelegate: NSObject, NSPopoverDelegate {
    private let onClose: () -> Void
    init(onClose: @escaping () -> Void) { self.onClose = onClose }
    func popoverDidClose(_ notification: Notification) { onClose() }
}
