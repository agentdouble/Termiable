import AppKit

public struct AgentUsageState {
    public var snapshot: AgentUsageSnapshot?
    public var error: String?
    public var isRefreshing: Bool

    public init(snapshot: AgentUsageSnapshot? = nil, error: String? = nil, isRefreshing: Bool = false) {
        self.snapshot = snapshot
        self.error = error
        self.isRefreshing = isRefreshing
    }
}

@MainActor
public final class AgentUsageMonitor {
    public var onUpdate: ((SessionAgent, AgentUsageState) -> Void)?
    private var states: [SessionAgent: AgentUsageState] = [:]
    private var lastAttempt: [SessionAgent: Date] = [:]
    private var retryAfter: [SessionAgent: Date] = [:]
    private var tasks: [SessionAgent: Task<Void, Never>] = [:]
    private var timer: Timer?
    private var activation: NSObjectProtocol?

    public init() {}

    deinit {
        timer?.invalidate()
        if let activation { NotificationCenter.default.removeObserver(activation) }
        for task in tasks.values { task.cancel() }
    }

    public func start() {
        guard timer == nil else { return }
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
    }

    public func refresh(_ agent: SessionAgent, manual: Bool = true) {
        let now = Date()
        guard tasks[agent] == nil, retryAfter[agent].map({ $0 <= now }) ?? true,
              lastAttempt[agent].map({ now.timeIntervalSince($0) >= (manual ? 30 : 300) }) ?? true else { return }
        lastAttempt[agent] = now
        var state = states[agent] ?? AgentUsageState()
        state.isRefreshing = true
        states[agent] = state
        onUpdate?(agent, state)
        tasks[agent] = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                do { return Result<AgentUsageSnapshot, Error>.success(try await AgentUsageSource.load(agent)) }
                catch { return .failure(error) }
            }.value
            guard let self, !Task.isCancelled else { return }
            var state = self.states[agent] ?? AgentUsageState()
            state.isRefreshing = false
            switch result {
            case .success(let snapshot): state.snapshot = snapshot; state.error = nil
            case .failure(let error):
                state.error = (error as? AgentUsageError)?.errorDescription ?? "Le quota n’a pas pu être actualisé."
                if case AgentUsageError.rateLimited(let until) = error { self.retryAfter[agent] = until }
                if case AgentUsageError.signIn = error { state.snapshot = nil }
                if case AgentUsageError.expiredSession = error { state.snapshot = nil }
            }
            self.states[agent] = state
            self.tasks[agent] = nil
            self.onUpdate?(agent, state)
        }
    }

    private func tick() {
        for agent in SessionAgent.usageProviders {
            // Redraw expired measurements, including while offline.
            onUpdate?(agent, states[agent] ?? AgentUsageState())
            if NSApp.isActive { refresh(agent, manual: false) }
        }
    }
}
