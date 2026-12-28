import Foundation

/// How a folder relates to a CTO tab.
public enum CTOScopeMembership: Equatable, Sendable {
    case none
    /// One of the additional folders, which can be removed.
    case attached
    /// The CTO's own root folder, never listed again among the additional ones.
    case primary
}

/// Identifies a folder on this Mac (`connectionID == nil`) or on an SSH machine, whatever its spelling.
struct CTOScopeLocation: Equatable {
    let connectionID: UUID?
    let path: String

    init(directory: String, connectionID: UUID?) {
        self.connectionID = connectionID
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        if connectionID == nil {
            path = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
        } else {
            // A remote path is only meaningful on its machine: ignore trailing slashes, nothing else.
            var remote = trimmed
            while remote.count > 1, remote.hasSuffix("/") { remote.removeLast() }
            path = remote
        }
    }
}

extension CTOScopeTarget {
    /// A Termiable project, labelled with its machine when it is remote.
    /// Passing the project's own identifier keeps its workers attached when it is switched off and on again.
    public init(id: UUID = UUID(), projectName: String, path: String, connectionID: UUID?, connectionName: String?) {
        self.init(id: id, label: connectionName.map { "\($0):\(projectName)" } ?? projectName, directory: path,
                  connectionID: connectionID, connectionName: connectionName)
    }

    var location: CTOScopeLocation { CTOScopeLocation(directory: directory, connectionID: connectionID) }
}

/// `primaryConnectionID` is the machine hosting the tab's session: the tab state itself does not store it.
public extension ChatableTabState {
    func ctoMembership(directory: String, connectionID: UUID?, primaryConnectionID: UUID?) -> CTOScopeMembership {
        let location = CTOScopeLocation(directory: directory, connectionID: connectionID)
        if !ctoProjectsOnly, location == CTOScopeLocation(directory: self.directory, connectionID: primaryConnectionID) { return .primary }
        return ctoTargets?.contains { $0.location == location } == true ? .attached : .none
    }

    /// Returns false when the folder is already covered, as the primary folder or as a target.
    @discardableResult
    mutating func addCTOTarget(_ target: CTOScopeTarget, primaryConnectionID: UUID?) -> Bool {
        guard mode == .cto, !target.directory.isEmpty,
              ctoMembership(directory: target.directory, connectionID: target.connectionID,
                            primaryConnectionID: primaryConnectionID) == .none else { return false }
        ctoTargets = (ctoTargets ?? []) + [target]
        return true
    }

    @discardableResult
    mutating func removeCTOTargets(where matches: (CTOScopeTarget) -> Bool) -> Bool {
        guard mode == .cto, let current = ctoTargets else { return false }
        let kept = current.filter { !matches($0) }
        guard kept.count != current.count else { return false }
        ctoTargets = kept.isEmpty ? nil : kept
        return true
    }

    /// Adds the folder, or removes it when it is already attached. The primary folder stays untouched.
    @discardableResult
    mutating func toggleCTOTarget(_ target: CTOScopeTarget, primaryConnectionID: UUID?) -> Bool {
        switch ctoMembership(directory: target.directory, connectionID: target.connectionID,
                             primaryConnectionID: primaryConnectionID) {
        case .primary: return false
        case .attached: return removeCTOTargets { $0.location == target.location }
        case .none: return addCTOTarget(target, primaryConnectionID: primaryConnectionID)
        }
    }
}
