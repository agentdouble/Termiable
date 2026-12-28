import AppKit
import AppUI

// MARK: - CTO Workers: active bar, closed list, inspector

extension ChatableView {
    func configureActiveWorkersBar() {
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
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.contentSize = CTOWorkerInspectorController.size
        // Anchored to the tab, not to the card: the card leaves the bar when its worker finishes.
        popover.show(relativeTo: convert(anchor.bounds, from: anchor), of: self, preferredEdge: .minY)
        activeWorkerPopover = popover
        activeWorkerInspector = controller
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
