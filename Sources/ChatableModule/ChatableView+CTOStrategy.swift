import Foundation

extension ChatableView {
    /// Only for a CTO of this Mac: one that runs over SSH has no `mimpli` command to reach the notes.
    var ctoStrategyMemory: CTOStrategyMemory? {
        guard state.mode == .cto, !isRemoteTab, let memory = ctoStrategyMemoryProvider?(), memory.isAvailable else { return nil }
        return memory
    }

    func ctoStrategyIndex() -> CTOStrategyIndex? {
        ctoStrategyMemory?.index(of: ctoStrategyTargets)
    }

    /// The enabled projects, and the folder of the tab itself when CTO was opened in one.
    private var ctoStrategyTargets: [CTOScopeTarget] {
        let targets = state.ctoTargets ?? []
        return state.ctoProjectsOnly ? targets : [CTOScopeTarget(directory: state.directory)] + targets
    }

    /// Project whose note is read or written. A disabled project is refused, like for workers.
    public func ctoStrategyTarget(id: UUID?) throws -> CTOScopeTarget {
        if id == nil, !state.ctoProjectsOnly { return CTOScopeTarget(directory: state.directory) }
        return try CTOProjectScope.resolve(path: nil, targetID: id, connectionID: nil, targets: state.ctoTargets ?? []).target
    }
}
