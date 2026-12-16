import AppKit

extension WorkspaceController {
    func configureSoftwareFactory() {
        detail.softwareFactory.remoteBridge = remoteKanbanBridge
        detail.softwareFactory.onSelectMachine = { [weak self] connectionID in
            self?.selectKanbanMachine(connectionID: connectionID)
        }
        detail.softwareFactory.onOpenURL = { [weak self] url in
            guard let self, KanbanTicket.validWebURL(url.absoluteString) != nil else { return }
            _ = openExternalURL(url)
        }
        detail.softwareFactory.onVisibilityChanged = { [weak self] visible in
            guard let self else { return }
            let becameVisible = visible && !self.sfViewVisible
            self.sfViewVisible = visible
            self.reconcileSoftwareFactoryPolling()
            if becameVisible && self.activeTab == .factory {
                self.detail.softwareFactory.refresh(force: false)
            }
        }
    }

    func showSoftwareFactory(
        section: SoftwareFactoryController.Section? = nil,
        project: String? = nil
    ) {
        syncKanbanConnections()
        let wasVisible = sfViewVisible && activeTab == .factory
        showTab(.factory)
        detail.softwareFactory.prepareToShow(section: section, project: project, skipIfAlreadyFetching: !wasVisible)
        reconcileSoftwareFactoryPolling()
    }

    func reconcileSoftwareFactoryPolling() {
        let shouldPoll = activeTab == .factory && sfViewVisible
        if shouldPoll {
            guard sfPollTimer == nil else { return }
            let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
                self?.detail.softwareFactory.refresh(force: false)
            }
            RunLoop.main.add(timer, forMode: .common)
            sfPollTimer = timer
        } else {
            invalidateSoftwareFactoryPollTimer()
        }
    }

    func stopSoftwareFactory() {
        invalidateSoftwareFactoryPollTimer()
    }

    private func invalidateSoftwareFactoryPollTimer() {
        sfPollTimer?.invalidate()
        sfPollTimer = nil
    }
}
