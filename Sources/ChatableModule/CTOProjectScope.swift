import Foundation
import RemoteSSH

/// Scope of the CTO view: the enabled projects stand side by side, without any folder of its own around them.
enum CTOProjectScope {
    struct Match: Equatable {
        let target: CTOScopeTarget
        let subpath: String?
    }

    // MARK: Dispatch

    /// Finds the enabled project a worker must run in. Never falls back on a folder that was not enabled.
    static func resolve(path: String?, targetID: UUID?, connectionID: UUID?, targets: [CTOScopeTarget]) throws -> Match {
        guard !targets.isEmpty else { throw CTOWorkerError.noProjectEnabled }
        let request = cleaned(path)
        if let targetID {
            guard let target = targets.first(where: { $0.id == targetID }) else { throw CTOWorkerError.targetNotFound(targetID) }
            return Match(target: target, subpath: request)
        }
        let candidates = connectionID.map { id in targets.filter { $0.connectionID == id } } ?? targets
        guard let request else {
            guard candidates.count == 1 else { throw CTOWorkerError.projectRequired(targets.map(\.label)) }
            return Match(target: candidates[0], subpath: nil)
        }
        if isAbsolute(request) {
            let containing = candidates.filter { $0.contains(request) }
            let deepest = containing.map(\.directory.count).max()
            let matches = containing.filter { $0.directory.count == deepest }
            if matches.count == 1 { return Match(target: matches[0], subpath: request) }
            guard matches.isEmpty else { throw CTOWorkerError.projectRequired(matches.map(\.label)) }
            // The machine itself decides for a single project: its folder may be written with `~` or through a link.
            guard candidates.count == 1 else { throw CTOScopeError.outsideRoot(request) }
            return Match(target: candidates[0], subpath: request)
        }
        // A label names one project for certain; a bare name may exist on several machines.
        for names in [{ [$0.label] }, { [$0.nameWithoutMachine, $0.folderName] }] as [(CTOScopeTarget) -> [String]] {
            let matches = candidates.compactMap { target in
                names(target).sorted { $0.count > $1.count }.lazy.compactMap { name in
                    subpath(of: request, under: name).map { (length: name.count, match: Match(target: target, subpath: $0)) }
                }.first
            }
            let longest = matches.map(\.length).max()
            let best = matches.filter { $0.length == longest }.map(\.match)
            if best.count == 1 { return best[0] }
            if best.count > 1 { throw CTOWorkerError.projectRequired(best.map(\.target.label)) }
        }
        guard candidates.count == 1 else { throw CTOWorkerError.projectRequired(targets.map(\.label)) }
        return Match(target: candidates[0], subpath: request)
    }

    /// Whether a worker launched earlier still belongs to an enabled project.
    static func covers(_ worker: CTOWorkerRecord, targets: [CTOScopeTarget]) -> Bool {
        targets.contains {
            $0.id == worker.targetID || ($0.connectionID == worker.connectionID && $0.contains(worker.directory))
        }
    }

    private static func cleaned(_ path: String?) -> String? {
        var value = (path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("./") || value.hasPrefix(".\\") { value.removeFirst(2) }
        while value.count > 1, (value.hasSuffix("/") || (value.hasSuffix("\\") && value.count > 3)) {
            value.removeLast()
        }
        return value.isEmpty || value == "." ? nil : value
    }

    private static func isAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("~") || RemotePath.isWindowsPath(path)
    }

    private static func subpath(of request: String, under name: String) -> String? {
        if request.caseInsensitiveCompare(name) == .orderedSame { return "." }
        let lowerReq = request.lowercased()
        let lowerName = name.lowercased()
        if lowerReq.hasPrefix(lowerName + "/") || lowerReq.hasPrefix(lowerName + "\\") {
            return String(request.dropFirst(name.count + 1))
        }
        return nil
    }

    // MARK: Prompt

    /// Sent with every message: the user may switch projects on and off between two turns.
    static func promptSection(_ targets: [CTOScopeTarget]) -> String {
        guard !targets.isEmpty else {
            return """
            [Projets activés]
            Aucun projet n’est activé. Tu peux discuter, mais tu n’as accès à aucun dossier et tu ne peux lancer aucun agent tant qu’aucun projet n’est coché. Si l’utilisateur demande d’activer, ajouter, créer ou rechercher un projet, utilise directement `mimpli call cto_project_*` (`cto_project_list`, `cto_project_search`, `cto_project_set_enabled`, `cto_project_add`, `cto_project_create`).
            """
        }
        return """
        [Projets activés — seuls dossiers autorisés]
        \(CTOPromptBuilder.formatTargetsList(targets))
        """
    }

    static func instructions(_ targets: [CTOScopeTarget]) -> String {
        """
        Périmètre strict autorisé : uniquement les projets que l’utilisateur a activés dans la barre latérale de CTO, listés ci-dessous. Cette liste peut changer à chaque message : seule la plus récente compte. Ne lis, ne modifies et ne lances rien en dehors de ces dossiers. Ton dossier courant est un espace de travail neutre qui ne contient aucun projet.

        \(promptSection(targets))
        """
    }
}

public extension CTOScopeTarget {
    /// Last component of the folder, without its machine.
    var folderName: String {
        let name = isRemote ? RemotePath.lastComponent(of: location.path) : URL(fileURLWithPath: location.path).lastPathComponent
        return name.isEmpty ? directory : name
    }

    /// `radis:formable` reads `formable` where the machine is already shown.
    var nameWithoutMachine: String {
        guard let connectionName, label.hasPrefix(connectionName + ":") else { return label }
        return String(label.dropFirst(connectionName.count + 1))
    }

    func isSameFolder(as other: CTOScopeTarget) -> Bool { location == other.location }
}

extension CTOScopeTarget {
    /// A remote path is compared as written: only its machine can resolve links.
    func contains(_ path: String) -> Bool {
        if isRemote {
            return RemotePath.contains(parent: location.path, child: path)
        }
        if RemotePath.isWindowsPath(path) {
            return false
        }
        func canonical(_ path: String) -> String {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardizedFileURL.path
        }
        let root = canonical(location.path), candidate = canonical(path)
        return candidate == root || candidate.hasPrefix(root == "/" ? root : root + "/")
    }
}

public extension Array where Element == CTOScopeTarget {
    /// Local folders the orchestrator itself may read, besides the one it runs in.
    var localDirectories: [String] {
        filter { !$0.isRemote }.map { ($0.directory as NSString).expandingTildeInPath }.filter {
            var isDirectory = ObjCBool(false)
            return FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }
}
