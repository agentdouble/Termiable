import AppUI
import Foundation

/// Kanban mode: development tasks become Factory Studio tickets, whose progress wakes CTO up.
extension ChatableView {
    public var isKanbanModeEnabled: Bool { state.ctoKanban.isEnabled }

    public func setCTOKanbanMode(_ enabled: Bool) {
        guard state.mode == .cto, !isRemoteTab, state.ctoKanban.isEnabled != enabled else { return }
        applyCTOKanban { $0.isEnabled = enabled }
        updateSettingsPill()
        syncKanbanWatch()
    }

    /// Only for a CTO of this Mac, like the other `mimpli` tools. Works whether the mode is on or not.
    public func ctoKanbanBridge() throws -> CTOKanbanBridge {
        guard state.mode == .cto, !isRemoteTab, let client = ctoFactoryStudioProvider?() else { throw CTOKanbanError.unavailable }
        return CTOKanbanBridge(client: client, targets: ctoStrategyTargets)
    }

    /// Tickets to name in the prompts, `nil` when the mode is off.
    var ctoKanbanTickets: [CTOKanbanTrackedTicket]? {
        state.mode == .cto && !isRemoteTab && state.ctoKanban.isEnabled ? state.ctoKanban.tracked : nil
    }

    /// Follows a ticket CTO has just created or changed.
    public func trackKanbanTicket(_ ticket: CTOKanbanTicket) {
        kanbanWatch.discardPendingRefresh()
        pendingKanbanEvents.removeAll { $0.ticket.id == ticket.id }
        applyCTOKanban { $0.track(ticket) }
        syncKanbanWatch()
    }

    // MARK: Watch

    /// Reads the board from time to time, only while there is something to follow.
    func syncKanbanWatch() {
        guard ctoKanbanTickets?.isEmpty == false else {
            pendingKanbanEvents = []
            return kanbanWatch.stop()
        }
        kanbanWatch.start(every: ctoKanbanRefreshInterval) { [weak self] in self?.refreshKanbanTickets() }
    }

    func refreshKanbanTickets() {
        guard let known = ctoKanbanTickets, !known.isEmpty, let client = ctoFactoryStudioProvider?(), let token = kanbanWatch.beginRefresh() else { return }
        Task { @MainActor [weak self] in
            // A closed Factory Studio is not an event: the next refresh catches up.
            let result = try? await client.progress(of: known)
            guard let self, kanbanWatch.endRefresh(token), let result else { return }
            apply(result)
        }
    }

    private func apply(_ progress: CTOKanbanProgress) {
        guard ctoKanbanTickets != nil else { return }
        var events: [CTOKanbanEvent] = []
        applyCTOKanban { events = $0.observe(progress.tickets, isReviewAutomatic: progress.isReviewAutomatic) }
        pendingKanbanEvents = events
        syncKanbanWatch()
        if !isRunning, !isCompactingContext { dispatchPendingCTOEvents() }
    }

    /// Hands the pending events over to the turn about to start.
    func takeKanbanEvents() -> [CTOKanbanEvent] {
        let events = pendingKanbanEvents
        pendingKanbanEvents = []
        guard !events.isEmpty else { return [] }
        applyCTOKanban { $0.acknowledge(events) }
        syncKanbanWatch()
        return events
    }
}

struct CTOKanbanProgress: Sendable {
    let tickets: [CTOKanbanTicket]
    let isReviewAutomatic: Bool
}

extension CTOFactoryStudioClient {
    func progress(of known: [CTOKanbanTrackedTicket]) async throws -> CTOKanbanProgress {
        let columns = Dictionary(known.map { ($0.id, $0.column) }, uniquingKeysWith: { first, _ in first })
        let tickets = try await board().tickets.filter { columns[$0.id] != nil }
        // Without an agent to review it, a ticket in review waits for the user.
        let entersReview = tickets.contains { $0.column == .review && columns[$0.id] != .review }
        let isReviewAutomatic = entersReview ? try await listeners().contains { $0.takes(.review, level: nil) } : true
        return CTOKanbanProgress(tickets: tickets, isReviewAutomatic: isReviewAutomatic)
    }
}

/// Timer of the board, one refresh at a time.
final class CTOKanbanWatch {
    private var timer: Timer?
    private var refresh: UUID?

    var isRunning: Bool { timer != nil }

    deinit { timer?.invalidate() }

    func start(every interval: TimeInterval, _ action: @escaping () -> Void) {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { _ in action() }
        timer.tolerance = interval / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        refresh = nil
    }

    func beginRefresh() -> UUID? {
        guard refresh == nil else { return nil }
        let token = UUID()
        refresh = token
        return token
    }

    /// False when the answer is older than what CTO has done since.
    func endRefresh(_ token: UUID) -> Bool {
        guard refresh == token else { return false }
        refresh = nil
        return true
    }

    func discardPendingRefresh() { refresh = nil }
}
