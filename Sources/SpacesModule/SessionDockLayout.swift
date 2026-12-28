import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import Foundation

public enum DockEdge: String, CaseIterable, Sendable {
    case center, left, right, top, bottom
}

public struct DockGroup: Codable, Equatable, Sendable {
    public var id: UUID
    public var tabs: [UUID]
    public var selected: UUID

    public init(id: UUID = UUID(), tabs: [UUID], selected: UUID) {
        self.id = id
        self.tabs = tabs
        self.selected = selected
    }
}

public indirect enum DockNode: Codable, Equatable, Sendable {
    case group(DockGroup)
    case split(id: UUID, direction: TerminalSplitDirection, fraction: Double, first: DockNode, second: DockNode)

    public var groups: [DockGroup] {
        switch self {
        case .group(let group): return [group]
        case .split(_, _, _, let first, let second): return first.groups + second.groups
        }
    }

    public var structure: String {
        switch self {
        case .group(let group): return group.id.uuidString
        case .split(let id, _, _, let first, let second): return "\(id)(\(first.structure),\(second.structure))"
        }
    }

    public func mapGroups(_ transform: (DockGroup) -> DockGroup?) -> DockNode? {
        switch self {
        case .group(let group): return transform(group).map(DockNode.group)
        case .split(let id, let direction, let fraction, let first, let second):
            let a = first.mapGroups(transform), b = second.mapGroups(transform)
            if let a, let b { return .split(id: id, direction: direction, fraction: fraction, first: a, second: b) }
            return a ?? b
        }
    }

    public func replacing(_ groupID: UUID, with replacement: DockNode) -> DockNode {
        switch self {
        case .group(let group): return group.id == groupID ? replacement : self
        case .split(let id, let direction, let fraction, let first, let second):
            return .split(id: id, direction: direction, fraction: fraction,
                          first: first.replacing(groupID, with: replacement), second: second.replacing(groupID, with: replacement))
        }
    }

    public func resizing(_ splitID: UUID, fraction value: Double) -> DockNode {
        switch self {
        case .group: return self
        case .split(let id, let direction, let fraction, let first, let second):
            return .split(id: id, direction: direction, fraction: id == splitID ? value : fraction,
                          first: first.resizing(splitID, fraction: value), second: second.resizing(splitID, fraction: value))
        }
    }
}

/// Only identities and geometry. Moving a tab never recreates its terminal or browser.
public struct SessionDockLayout: Codable, Equatable {
    public var root: DockNode
    public var activeGroup: UUID

    public init(tabs: [UUID], selected: UUID) {
        let group = DockGroup(tabs: tabs, selected: selected)
        root = .group(group)
        activeGroup = group.id
    }

    public var selected: UUID? { root.groups.first { $0.id == activeGroup }?.selected }

    /// Old documents start with one group; stale/duplicate references are repaired
    /// without losing newly created tabs or the remaining split arrangement.
    public mutating func reconcile(tabs: [UUID], selected: UUID) {
        guard !tabs.isEmpty else { return }
        let available = Set(tabs)
        var seen = Set<UUID>(), groupIDs = Set<UUID>()
        let cleaned = root.mapGroups { original in
            var group = original
            if !groupIDs.insert(group.id).inserted { group.id = UUID() }
            let oldSelectedIndex = original.tabs.firstIndex(of: group.selected)
            group.tabs = group.tabs.filter { available.contains($0) && seen.insert($0).inserted }
            guard let first = group.tabs.first else { return nil }
            if !group.tabs.contains(group.selected) {
                if let oldSelectedIndex {
                    let survivingBefore = original.tabs.prefix(oldSelectedIndex).filter { group.tabs.contains($0) }.count
                    group.selected = group.tabs[min(survivingBefore, group.tabs.count - 1)]
                } else {
                    group.selected = first
                }
            }
            return group
        }
        guard let cleaned else { self = SessionDockLayout(tabs: tabs, selected: selected); return }
        root = cleaned
        if !root.groups.contains(where: { $0.id == activeGroup }) { activeGroup = root.groups[0].id }
        let added = tabs.filter { !seen.contains($0) }
        root = root.mapGroups { original in
            var group = original
            if group.id == activeGroup { group.tabs += added }
            return group
        }!
        select(selected)
    }

    public mutating func select(_ tab: UUID) {
        guard let group = root.groups.first(where: { $0.tabs.contains(tab) }) else { return }
        activeGroup = group.id
        root = root.mapGroups { original in
            var value = original
            if value.id == group.id { value.selected = tab }
            return value
        }!
    }

    public func canMove(_ tab: UUID, to groupID: UUID, edge: DockEdge) -> Bool {
        guard let source = root.groups.first(where: { $0.tabs.contains(tab) }),
              root.groups.contains(where: { $0.id == groupID }) else { return false }
        return edge == .center || source.id != groupID || source.tabs.count > 1
    }

    @discardableResult
    public mutating func move(_ tab: UUID, to groupID: UUID, edge: DockEdge, index: Int? = nil) -> Bool {
        guard canMove(tab, to: groupID, edge: edge),
              let source = root.groups.first(where: { $0.tabs.contains(tab) }) else { return false }
        // A same-strip index refers to the original insertion boundary.
        var insertion = index
        if edge == .center, source.id == groupID, let old = source.tabs.firstIndex(of: tab), let index, old < index {
            insertion = index - 1
        }
        if edge == .center, source.id == groupID {
            var target = source
            target.tabs.removeAll { $0 == tab }
            target.tabs.insert(tab, at: max(0, min(insertion ?? target.tabs.count, target.tabs.count)))
            target.selected = tab
            root = root.replacing(groupID, with: .group(target))
            activeGroup = groupID
            return true
        }
        let originalTarget = root.groups.first { $0.id == groupID }!
        let removed = root.mapGroups { original in
            var group = original
            group.tabs.removeAll { $0 == tab }
            guard let first = group.tabs.first else { return nil }
            if group.selected == tab { group.selected = first }
            return group
        }
        if edge == .center {
            var target = removed?.groups.first { $0.id == groupID } ?? originalTarget
            target.tabs.removeAll { $0 == tab }
            target.tabs.insert(tab, at: max(0, min(insertion ?? target.tabs.count, target.tabs.count)))
            target.selected = tab
            root = removed?.replacing(groupID, with: .group(target)) ?? .group(target)
            activeGroup = target.id
        } else {
            guard let removed, let target = removed.groups.first(where: { $0.id == groupID }) else { return false }
            let added = DockGroup(tabs: [tab], selected: tab)
            let leading = edge == .left || edge == .top
            let branch = DockNode.split(id: UUID(), direction: edge == .left || edge == .right ? .right : .down,
                                        fraction: 0.5, first: .group(leading ? added : target), second: .group(leading ? target : added))
            root = removed.replacing(groupID, with: branch)
            activeGroup = added.id
        }
        return true
    }

    public mutating func resize(_ splitID: UUID, fraction: Double) {
        guard fraction.isFinite else { return }
        root = root.resizing(splitID, fraction: max(0.05, min(0.95, fraction)))
    }

    /// Chooses the surviving neighbor tab when `removed` tabs close, keeping the
    /// current selection untouched if it is not among the closing tabs.
    public func neighboringTab(afterClosing removed: Set<UUID>, activeTab: UUID) -> UUID? {
        if !removed.contains(activeTab) { return activeTab }
        let groups = root.groups
        if let groupIndex = groups.firstIndex(where: { $0.tabs.contains(activeTab) }) {
            let group = groups[groupIndex]
            let remaining = group.tabs.filter { !removed.contains($0) }
            if !remaining.isEmpty {
                let oldIndex = group.tabs.firstIndex(of: activeTab) ?? 0
                let survivingBefore = group.tabs.prefix(oldIndex).filter { !removed.contains($0) }.count
                return remaining[min(survivingBefore, remaining.count - 1)]
            }
            let survivingGroups = groups.filter { $0.tabs.contains { !removed.contains($0) } }
            guard !survivingGroups.isEmpty else { return nil }
            let groupsBefore = groups.prefix(groupIndex).filter { $0.tabs.contains { !removed.contains($0) } }.count
            let neighborGroup = survivingGroups[min(groupsBefore, survivingGroups.count - 1)]
            if !removed.contains(neighborGroup.selected) { return neighborGroup.selected }
            let neighborRemaining = neighborGroup.tabs.filter { !removed.contains($0) }
            let oldSelectedIndex = neighborGroup.tabs.firstIndex(of: neighborGroup.selected) ?? 0
            let before = neighborGroup.tabs.prefix(oldSelectedIndex).filter { !removed.contains($0) }.count
            return neighborRemaining[min(before, neighborRemaining.count - 1)]
        }
        return groups.flatMap(\.tabs).first { !removed.contains($0) }
    }
}
