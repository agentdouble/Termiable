import Foundation

public enum CTOStrategyError: LocalizedError, Equatable {
    case memoryUnavailable
    case invalidProjectName
    case unreadable(String)
    case emptyContent
    case unclosedCodeBlock
    case revisionRequired(CTOStrategySection)
    case outdatedRevision(CTOStrategySection)
    case unexpectedStructure(String)
    case busy(String)

    public var errorDescription: String? {
        switch self {
        case .memoryUnavailable:
            return "La mémoire Obsidian partagée est introuvable sur cette machine (~/.work-environment/memory)."
        case .invalidProjectName:
            return "Le nom de ce projet ne permet pas de créer un dossier dans la mémoire."
        case .unreadable(let path):
            return "La fiche stratégique n’est pas lisible en UTF-8 et n’a pas été modifiée : \(path)"
        case .emptyContent:
            return "Le contenu à ajouter est vide."
        case .unclosedCodeBlock:
            return "Le contenu ouvre un bloc de code sans le fermer. Rien n’a été écrit."
        case .revisionRequired(let section):
            return "La section `\(section.rawValue)` contient déjà du texte. Lis-la avec `cto_memory_read`, puis passe sa `revision` pour la remplacer. Rien n’a été écrit."
        case .outdatedRevision(let section):
            return "La section `\(section.rawValue)` a changé depuis ta lecture. Relis-la avec `cto_memory_read` et réapplique ta modification. Rien n’a été écrit."
        case .unexpectedStructure(let path):
            return "La structure de la fiche ne permet pas une modification sûre (bloc de code non fermé ?). Rien n’a été écrit : \(path)"
        case .busy(let path):
            return "La fiche est en cours de modification ailleurs. Réessaie : \(path)"
        }
    }
}

/// Strategy note of one project as stored on disk.
public struct CTOStrategySnapshot: Equatable, Sendable {
    public let url: URL
    public let exists: Bool
    public let updated: String?
    /// Sections that hold something.
    public let bodies: [CTOStrategySection: String]

    public func revision(of section: CTOStrategySection) -> String? {
        bodies[section].map(CTOStrategyNote.revision(of:))
    }
}

/// One line per existing note: enough for CTO to know what it can read, without its content.
public struct CTOStrategyIndex: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let label: String
        public let updated: String?
        public let sections: [CTOStrategySection]
    }

    public let entries: [Entry]

    public init(entries: [Entry]) { self.entries = entries }
}

/// Strategic memory of the projects, one Obsidian note each:
/// `<memory>/Projects/<project>/Strategie CTO - <project>.md`.
/// The other notes of the vault are never written.
public final class CTOStrategyMemory: @unchecked Sendable {
    public enum Mode: String, Sendable { case append, replace }

    /// The vault shared between the work machines. Only the running app uses it: tests pass their own folder.
    public static let shared = CTOStrategyMemory(
        root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".work-environment/memory", isDirectory: true),
        sync: CTOStrategySync()
    )

    private let root: URL
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private let indexQueue = DispatchQueue(label: "Termiable.CTOStrategyIndex", qos: .userInitiated)
    private let indexSlot = DispatchSemaphore(value: 1)
    public let sync: CTOStrategySync?

    public init(root: URL, sync: CTOStrategySync? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root
        self.sync = sync
        self.now = now
    }

    /// The vault is never created here: a machine without it simply has no strategic memory.
    public var isAvailable: Bool { Self.isDirectory(root) }

    // MARK: Reading

    public func read(_ target: CTOScopeTarget) throws -> CTOStrategySnapshot {
        try lock.withLock {
            let location = try locate(target)
            guard let text = try contents(of: location.url)?.text else {
                return CTOStrategySnapshot(url: location.url, exists: false, updated: nil, bodies: [:])
            }
            return Self.snapshot(CTOStrategyNote(text: text), at: location.url)
        }
    }

    /// Existing notes of these projects, or `nil` without a vault. A vault that does not answer quickly (permission
    /// prompt, slow disk) is skipped for this message rather than blocking it.
    public func index(of targets: [CTOScopeTarget], timeout: TimeInterval = 0.4) -> CTOStrategyIndex? {
        guard indexSlot.wait(timeout: .now()) == .success else { return nil }
        final class Box: @unchecked Sendable { var value: CTOStrategyIndex? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        indexQueue.async { [self] in
            if isAvailable {
                box.value = CTOStrategyIndex(entries: targets.compactMap { target in
                    guard let note = try? read(target), note.exists else { return nil }
                    return .init(label: target.label, updated: note.updated,
                                 sections: CTOStrategySection.allCases.filter { note.bodies[$0] != nil })
                })
            }
            indexSlot.signal()
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success ? box.value : nil
    }

    // MARK: Writing

    /// Appends an entry, or replaces a section that was read in its current state.
    /// Returns the note and whether it changed.
    @discardableResult
    public func update(
        _ target: CTOScopeTarget,
        section: CTOStrategySection,
        content: String,
        mode: Mode = .append,
        revision: String? = nil
    ) throws -> (note: CTOStrategySnapshot, changed: Bool) {
        let result = try lock.withLock {
            let location = try locate(target)
            let cleaned = try CTOStrategyEntry.cleaned(content)
            guard mode == .replace || !cleaned.isEmpty else { throw CTOStrategyError.emptyContent }
            // Obsidian or a Git pull may write the note at the same moment: start again from the new text.
            for _ in 0..<3 {
                if let result = try apply(cleaned, mode: mode, revision: revision, section: section, at: location) { return result }
            }
            throw CTOStrategyError.busy(location.url.path)
        }
        if result.changed { sync?.schedule() }
        return result
    }

    private func apply(
        _ content: String, mode: Mode, revision: String?, section: CTOStrategySection, at location: Location
    ) throws -> (note: CTOStrategySnapshot, changed: Bool)? {
        let day = Self.day(now())
        let original = try contents(of: location.url)
        let before = original.map { CTOStrategyNote(text: $0.text) }
            ?? CTOStrategyNote(project: location.project, generalNote: location.generalNote, day: day)
        let oldBody = before.body(section)
        var note = before
        let newBody: String
        switch mode {
        case .append:
            let entry = CTOStrategyEntry.formatted(content, section: section, day: day)
            // The same event may be reported twice.
            if ("\n" + oldBody + "\n").contains("\n" + entry + "\n") {
                return (Self.snapshot(before, at: location.url), false)
            }
            note.append(entry, to: section)
            newBody = entry
        case .replace:
            if !oldBody.isEmpty {
                guard let revision else { throw CTOStrategyError.revisionRequired(section) }
                guard revision == CTOStrategyNote.revision(of: oldBody) else { throw CTOStrategyError.outdatedRevision(section) }
            }
            if oldBody == content {
                return (original == nil ? .init(url: location.url, exists: false, updated: nil, bodies: [:])
                            : Self.snapshot(before, at: location.url), false)
            }
            note.replace(section, with: content)
            newBody = content
        }
        note.setUpdated(day)

        // Nothing is written unless the result reads back as intended, with every other section intact.
        let written = CTOStrategyNote(text: note.text)
        let othersIntact = CTOStrategySection.allCases.allSatisfy { $0 == section || written.body($0) == before.body($0) }
        let body = written.body(section)
        let isExpected = mode == .replace ? body == newBody : body.contains(newBody) && body.count >= oldBody.count + newBody.count
        guard othersIntact, isExpected else { throw CTOStrategyError.unexpectedStructure(location.url.path) }

        guard try store(note.text, at: location.url, replacing: original?.data) else { return nil }
        return (Self.snapshot(written, at: location.url), true)
    }

    /// False when the file is no longer the one that was read.
    private func store(_ text: String, at url: URL, replacing original: Data?) throws -> Bool {
        let data = Data(text.utf8)
        guard let original else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do { try data.write(to: url, options: .withoutOverwriting) } catch CocoaError.fileWriteFileExists { return false }
            return true
        }
        let file = url.resolvingSymlinksInPath()
        guard try Data(contentsOf: file) == original else { return false }
        try data.write(to: file, options: .atomic)
        return true
    }

    // MARK: Location

    private struct Location {
        let url: URL
        let project: String
        /// Vault path of the project's main note, when it has one.
        let generalNote: String?
    }

    private func locate(_ target: CTOScopeTarget) throws -> Location {
        guard isAvailable else { throw CTOStrategyError.memoryUnavailable }
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        let names = [target.nameWithoutMachine, target.folderName]
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? [])
            .filter { !$0.hasPrefix(".") && Self.isDirectory(projects.appendingPathComponent($0)) }
        let folder: String
        if let existing = Self.match(names, in: folders) {
            folder = existing
        } else if let name = names.lazy.compactMap(Self.folderName(for:)).first {
            folder = name
        } else {
            throw CTOStrategyError.invalidProjectName
        }
        let directory = projects.appendingPathComponent(folder, isDirectory: true)
        let hasGeneralNote = FileManager.default.fileExists(atPath: directory.appendingPathComponent(folder + ".md").path)
        return Location(url: directory.appendingPathComponent("Strategie CTO - \(folder).md"), project: folder,
                        generalNote: hasGeneralNote ? "Projects/\(folder)/\(folder)" : nil)
    }

    /// Reuses the project's folder even when its case or separators differ. An ambiguous match is not a match.
    static func match(_ names: [String], in folders: [String]) -> String? {
        func loose(_ name: String) -> String {
            name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .filter { !" -_.".contains($0) }
        }
        for key in [{ $0 }, { $0.lowercased() }, loose] as [(String) -> String] {
            for name in names where !key(name).isEmpty {
                let found = folders.filter { key($0) == key(name) }
                if found.count == 1 { return found[0] }
            }
        }
        return nil
    }

    /// Name usable on every system and inside an Obsidian link.
    static func folderName(for name: String) -> String? {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|#^[]").union(.controlCharacters)
        let cleaned = name.components(separatedBy: forbidden).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .-~"))
        return cleaned.isEmpty ? nil : String(cleaned.prefix(80))
    }

    // MARK: Helpers

    private func contents(of url: URL) throws -> (data: Data, text: String)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) else { throw CTOStrategyError.unreadable(url.path) }
        return (data, text)
    }

    private static func snapshot(_ note: CTOStrategyNote, at url: URL) -> CTOStrategySnapshot {
        var bodies: [CTOStrategySection: String] = [:]
        for section in CTOStrategySection.allCases {
            let body = note.body(section)
            if !body.isEmpty { bodies[section] = body }
        }
        return CTOStrategySnapshot(url: url, exists: true, updated: note.updated, bodies: bodies)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func day(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

public extension CTOStrategySnapshot {
    /// A shortened section carries no revision: CTO cannot replace text it has not seen in full.
    func toControlDictionary(only requested: CTOStrategySection? = nil, maxChars: Int) -> [String: Any] {
        var contents: [String: Any] = [:]
        for section in requested.map({ [$0] }) ?? CTOStrategySection.allCases {
            guard let body = bodies[section] else {
                contents[section.rawValue] = ["content": ""]
                continue
            }
            if body.count <= maxChars {
                contents[section.rawValue] = ["content": body, "revision": CTOStrategyNote.revision(of: body)]
            } else {
                // The latest entries are at the end of a dated section.
                let kept = section.isDated ? "…" + String(body.suffix(maxChars)) : String(body.prefix(maxChars)) + "…"
                contents[section.rawValue] = ["content": kept, "truncated": true, "total_chars": body.count]
            }
        }
        var result: [String: Any] = ["path": url.path, "exists": exists, "sections": contents]
        if let updated { result["updated"] = updated }
        return result
    }
}
