import AppUI
import RemoteSSH
import AgentsCore
import AppKit
import Foundation
import TerminalSession

// MARK: - Autocomplete Data Models

public enum ChatableAutocompleteTrigger: Equatable, Sendable {
    case file(query: String, range: NSRange)
    case slash(query: String, range: NSRange)
}

public enum ChatableSlashAction: Equatable, Sendable {
    case goal
    case newConversation
    case compact
    case plan
    case openModelPicker
    case openEffortPicker
    case openHistory
    case openTerminal
    case skill(name: String, path: String)
}

public struct ChatableSlashCommand: Equatable, Sendable {
    public let command: String // e.g. "/compact"
    public let subtitle: String
    public let symbol: String
    public let action: ChatableSlashAction
}

public struct ChatableProjectMention: Equatable, Sendable {
    public let targetID: UUID
    public let name: String
    public let label: String
    public let directory: String
    public let connectionID: UUID?
    public let connectionName: String?

    public init(
        targetID: UUID = UUID(),
        name: String,
        label: String? = nil,
        directory: String,
        connectionID: UUID? = nil,
        connectionName: String? = nil
    ) {
        self.targetID = targetID
        self.name = name
        if let label, !label.isEmpty {
            self.label = label
        } else if let connectionName, !connectionName.isEmpty {
            self.label = "\(connectionName):\(name)"
        } else {
            self.label = name
        }
        self.directory = directory
        self.connectionID = connectionID
        self.connectionName = connectionName
    }

    public init(target: CTOScopeTarget) {
        self.targetID = target.id
        self.name = target.nameWithoutMachine
        self.label = target.label
        self.directory = target.directory
        self.connectionID = target.connectionID
        self.connectionName = target.connectionName
    }

    public var isRemote: Bool { connectionID != nil }

    public var machineLabel: String? {
        guard isRemote else { return nil }
        let trimmed = connectionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Distant" : trimmed
    }

    public var mentionToken: String {
        if name.contains(where: { $0.isWhitespace }) {
            return "@\"\(name)\""
        }
        return "@\(name)"
    }
}

public enum ChatableAutocompleteItem: Equatable, Sendable {
    case file(relativePath: String)
    case project(ChatableProjectMention)
    case slash(ChatableSlashCommand)

    public var title: String {
        switch self {
        case .file(let path):
            return URL(fileURLWithPath: path).lastPathComponent
        case .project(let project):
            return project.name
        case .slash(let cmd):
            return cmd.command
        }
    }

    public var subtitle: String? {
        switch self {
        case .file(let path):
            let dir = (path as NSString).deletingLastPathComponent
            return dir.isEmpty ? nil : dir
        case .project(let project):
            return project.machineLabel
        case .slash(let cmd):
            return cmd.subtitle
        }
    }
}

// MARK: - Trigger Detection & Text Replacement

public enum ChatableAutocompleteParser {
    /// Detects an active `/` command at the start of input or `@file` token right before `caretLocation`.
    public static func activeTrigger(in text: String, caretLocation: Int) -> ChatableAutocompleteTrigger? {
        let ns = text as NSString
        let safeCaret = max(0, min(caretLocation, ns.length))
        guard safeCaret > 0 else { return nil }
        let prefix = ns.substring(to: safeCaret)

        // 1. Slash command at the very start of input (single token without whitespace yet)
        if prefix.hasPrefix("/") {
            let afterSlash = String(prefix.dropFirst())
            if !afterSlash.contains(where: { $0.isWhitespace }) {
                return .slash(query: afterSlash, range: NSRange(location: 0, length: safeCaret))
            }
        }

        // 2. `@` mention immediately before caret (preceded by start-of-string, whitespace, or punctuation)
        var scan = safeCaret
        while scan > 0 {
            let ch = ns.character(at: scan - 1)
            // Stop on whitespace/newline
            if ch == 32 || ch == 9 || ch == 10 || ch == 13 {
                break
            }
            if ch == 64 { // '@'
                let atPos = scan - 1
                let boundaryOK: Bool
                if atPos == 0 {
                    boundaryOK = true
                } else {
                    let prev = ns.character(at: atPos - 1)
                    if let scalar = UnicodeScalar(prev) {
                        boundaryOK = isValidMentionBoundary(scalar)
                    } else {
                        boundaryOK = false
                    }
                }
                if boundaryOK {
                    let query = ns.substring(with: NSRange(location: atPos + 1, length: safeCaret - (atPos + 1)))
                    return .file(query: query, range: NSRange(location: atPos, length: safeCaret - atPos))
                }
                break
            }
            scan -= 1
        }
        return nil
    }

    private static func isValidMentionBoundary(_ scalar: UnicodeScalar) -> Bool {
        if CharacterSet.whitespacesAndNewlines.contains(scalar) {
            return true
        }
        if scalar == "_" || scalar == "@" {
            return false
        }
        return CharacterSet.punctuationCharacters.contains(scalar)
    }

    /// Formats a file path as an `@mention` relative to `baseDirectory` when inside it.
    public static func mentionToken(for url: URL, relativeTo baseDirectory: String) -> String {
        let targetPath = url.standardizedFileURL.path
        let resolvedTarget = url.resolvingSymlinksInPath().standardizedFileURL.path
        let expandedBase = (baseDirectory as NSString).expandingTildeInPath
        let baseURL = URL(fileURLWithPath: expandedBase).standardizedFileURL
        let base = baseURL.path
        let resolvedBase = baseURL.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        let resolvedPrefix = resolvedBase.hasSuffix("/") ? resolvedBase : resolvedBase + "/"
        let display: String
        if targetPath.hasPrefix(prefix) {
            display = String(targetPath.dropFirst(prefix.count))
        } else if resolvedTarget.hasPrefix(resolvedPrefix) {
            display = String(resolvedTarget.dropFirst(resolvedPrefix.count))
        } else {
            display = targetPath
        }
        if display.contains(where: { $0.isWhitespace }) {
            return "@\"\(display)\""
        }
        return "@\(display)"
    }
}

// MARK: - Slash Command & Local Skills Catalog

public enum ChatableSlashCatalog {
    public static let goalCommand = ChatableSlashCommand(
        command: "/goal",
        subtitle: "Poursuivre jusqu’à validation complète des critères",
        symbol: "target",
        action: .goal
    )

    public static let builtInCommands: [ChatableSlashCommand] = [
        ChatableSlashCommand(command: "/compact", subtitle: "Résumer et compacter le contexte", symbol: "arrow.down.right.and.arrow.up.left", action: .compact),
        ChatableSlashCommand(command: "/plan", subtitle: "Demander un plan avant d’implémenter", symbol: "list.bullet.clipboard", action: .plan),
        ChatableSlashCommand(command: "/new", subtitle: "Nouvelle discussion", symbol: "plus.bubble", action: .newConversation),
        ChatableSlashCommand(command: "/clear", subtitle: "Effacer et recommencer", symbol: "arrow.counterclockwise", action: .newConversation),
        ChatableSlashCommand(command: "/history", subtitle: "Reprendre une conversation précédente", symbol: "clock.arrow.circlepath", action: .openHistory),
        ChatableSlashCommand(command: "/model", subtitle: "Changer de modèle", symbol: "cpu", action: .openModelPicker),
        ChatableSlashCommand(command: "/effort", subtitle: "Changer l’effort de raisonnement", symbol: "gauge.with.dots.needle.67percent", action: .openEffortPicker),
        ChatableSlashCommand(command: "/terminal", subtitle: "Reprendre dans un terminal", symbol: "terminal", action: .openTerminal),
    ]

    public static func builtInCommands(for mode: ChatableMode) -> [ChatableSlashCommand] {
        mode == .cto ? [goalCommand] + builtInCommands : builtInCommands
    }

    public static func discoverAll(
        mode: ChatableMode = .direct,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [ChatableSlashCommand] {
        var result = builtInCommands(for: mode)
        var seen = Set(result.map { $0.command.lowercased() })

        let skillRoots: [URL] = [
            homeDirectory.appendingPathComponent(".work-environment/skills", isDirectory: true),
            homeDirectory.appendingPathComponent("Skillz/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".claude/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".codex/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/antigravity-cli/builtin/skills", isDirectory: true),
        ]

        let fm = FileManager.default
        var discovered: [ChatableSlashCommand] = []

        for root in skillRoots {
            let resolvedRoot = root.resolvingSymlinksInPath()
            guard let entries = try? fm.contentsOfDirectory(
                at: resolvedRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for entry in entries {
                let skillFile = entry.appendingPathComponent("SKILL.md")
                guard fm.fileExists(atPath: skillFile.path) else { continue }
                let meta = parseSkillFrontmatter(at: skillFile, fallbackName: entry.lastPathComponent)
                let slashName = "/\(meta.name)"
                let key = slashName.lowercased()
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                discovered.append(ChatableSlashCommand(
                    command: slashName,
                    subtitle: meta.description,
                    symbol: "sparkles",
                    action: .skill(name: meta.name, path: skillFile.path)
                ))
            }
        }

        discovered.sort { $0.command.localizedCaseInsensitiveCompare($1.command) == .orderedAscending }
        result.append(contentsOf: discovered)
        return result
    }

    public static func filter(_ commands: [ChatableSlashCommand], query raw: String, limit: Int = 9) -> [ChatableSlashCommand] {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(commands.prefix(limit)) }

        let scored: [(cmd: ChatableSlashCommand, rank: Int)] = commands.compactMap { cmd in
            let name = String(cmd.command.dropFirst()).lowercased()
            let sub = cmd.subtitle.lowercased()
            if name == q { return (cmd, 0) }
            if name.hasPrefix(q) { return (cmd, 1) }
            if name.contains(q) { return (cmd, 2) }
            if sub.contains(q) { return (cmd, 3) }
            return nil
        }
        return scored
            .sorted { a, b in
                if a.rank != b.rank { return a.rank < b.rank }
                return a.cmd.command.localizedCaseInsensitiveCompare(b.cmd.command) == .orderedAscending
            }
            .prefix(limit)
            .map(\.cmd)
    }

    private static func parseSkillFrontmatter(at fileURL: URL, fallbackName: String) -> (name: String, description: String) {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return (fallbackName, "Skill local")
        }
        let lines = text.components(separatedBy: .newlines)
        var name = fallbackName
        var description = "Skill local"
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return (name, description)
        }
        for line in lines.dropFirst().prefix(25) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }
            if let colon = trimmed.firstIndex(of: ":") {
                let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = trimmed[trimmed.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if key == "name", !value.isEmpty {
                    name = value
                } else if key == "description", !value.isEmpty {
                    description = value.count > 64 ? String(value.prefix(62)) + "…" : value
                }
            }
        }
        return (name, description)
    }
}

// MARK: - Folder File Indexer (Local & SSH)

public enum ChatableFileIndex {
    private static let ignoredDirectories: Set<String> = [
        ".git", ".build", ".swiftpm", "node_modules", "dist", "build",
        "DerivedData", "__pycache__", ".venv", "venv", ".next", ".turbo",
        ".cache", ".DS_Store", "Pods", "target", ".gradle",
    ]

    public static func scanLocal(directory: String, maxFiles: Int = 1800, maxDepth: Int = 5) -> [String] {
        let rootURL = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else { return [] }

        var results: [String] = []
        let basePrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

        func walk(_ dirURL: URL, depth: Int) {
            guard depth <= maxDepth, results.count < maxFiles else { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else { return }

            for item in items {
                guard results.count < maxFiles else { return }
                let name = item.lastPathComponent
                if ignoredDirectories.contains(name) { continue }
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                if values?.isDirectory == true {
                    if name.hasPrefix(".") && name != ".github" && name != ".vscode" { continue }
                    walk(item, depth: depth + 1)
                } else {
                    let full = item.standardizedFileURL.path
                    if full.hasPrefix(basePrefix) {
                        results.append(String(full.dropFirst(basePrefix.count)))
                    }
                }
            }
        }

        walk(rootURL, depth: 0)
        results.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return results
    }

    /// Files of several projects, with absolute paths since they share no root.
    public static func scanLocal(directories: [String], maxFiles: Int = 1800) -> [String] {
        guard !directories.isEmpty else { return [] }
        return directories.flatMap { directory in
            scanLocal(directory: directory, maxFiles: max(100, maxFiles / directories.count)).map { "\(directory)/\($0)" }
        }
    }

    public static func scanRemote(directory: String, connection: SSHConnection, maxFiles: Int = 1200) -> [String] {
        let script = """
        import os, sys
        root = os.path.expanduser(sys.argv[1])
        limit = int(sys.argv[2])
        skip = {'.git', '.build', 'node_modules', 'dist', 'build', '__pycache__', '.venv', '.next', 'target'}
        if not os.path.isdir(root):
            raise SystemExit(0)
        out = []
        base_depth = root.rstrip(os.sep).count(os.sep)
        for cur, dirs, files in os.walk(root):
            depth = cur.rstrip(os.sep).count(os.sep) - base_depth
            dirs[:] = [d for d in sorted(dirs) if d not in skip and not (d.startswith('.') and d not in {'.github'})]
            if depth >= 5:
                dirs[:] = []
            for f in sorted(files):
                if f in skip:
                    continue
                rel = os.path.relpath(os.path.join(cur, f), root)
                out.append(rel)
                if len(out) >= limit:
                    print('\\n'.join(out))
                    raise SystemExit(0)
        print('\\n'.join(out))
        """
        let raw: Data?
        if RemoteExecution.isWindows(connection, directory: directory, detectIfNeeded: true) {
            raw = try? RemoteExecution.runRaw(
                connection,
                command: WindowsRemoteAgentSupport.scanFilesCommand(directory: directory, maxFiles: maxFiles),
                timeout: 8
            )
        } else {
            let cmd = ShellQuote.command(["python3", "-c", script, directory, String(maxFiles)])
            raw = try? RemoteExecution.run(connection, command: cmd, timeout: 6)
        }
        guard let raw else {
            return []
        }
        let output = String(decoding: raw, as: UTF8.self)
        return output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public static func filter(_ files: [String], query raw: String, limit: Int = 10) -> [String] {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(files.prefix(limit)) }

        let scored: [(path: String, rank: Int)] = files.compactMap { path in
            let lowerPath = path.lowercased()
            let name = (lowerPath as NSString).lastPathComponent
            if name == q { return (path, 0) }
            if name.hasPrefix(q) { return (path, 1) }
            if lowerPath.hasPrefix(q) { return (path, 2) }
            if name.contains(q) { return (path, 3) }
            if lowerPath.contains(q) { return (path, 4) }
            return nil
        }

        return scored
            .sorted { a, b in
                if a.rank != b.rank { return a.rank < b.rank }
                if a.path.count != b.path.count { return a.path.count < b.path.count }
                return a.path.localizedCaseInsensitiveCompare(b.path) == .orderedAscending
            }
            .prefix(limit)
            .map(\.path)
    }
}

// MARK: - CTO Project Mention Catalog

public enum ChatableProjectMentionCatalog {
    public static func projects(
        targets: [CTOScopeTarget],
        discoveredProjects: [CTOProjectEntry] = [],
        projectsOnly: Bool = true
    ) -> [ChatableProjectMention] {
        var result: [ChatableProjectMention] = targets.map(ChatableProjectMention.init(target:))
        if !projectsOnly {
            for project in discoveredProjects {
                let alreadyPresent = result.contains {
                    !$0.isRemote && ($0.directory == project.relativePath || $0.name.caseInsensitiveCompare(project.name) == .orderedSame)
                }
                if !alreadyPresent {
                    result.append(ChatableProjectMention(
                        name: project.name,
                        label: project.name,
                        directory: project.relativePath
                    ))
                }
            }
        }
        return result
    }

    public static func filter(
        _ projects: [ChatableProjectMention],
        query raw: String,
        limit: Int = 10
    ) -> [ChatableProjectMention] {
        let q = normalize(raw)
        guard !q.isEmpty else { return Array(projects.prefix(limit)) }

        let scored: [(project: ChatableProjectMention, rank: Int, index: Int)] = projects.enumerated().compactMap { index, project in
            let name = normalize(project.name)
            let label = normalize(project.label)
            let machine = normalize(project.machineLabel ?? "")
            let directory = normalize(project.directory)

            if name == q { return (project, 0, index) }
            if name.hasPrefix(q) { return (project, 1, index) }
            if name.contains(q) { return (project, 2, index) }
            if label.hasPrefix(q) || (!machine.isEmpty && machine.hasPrefix(q)) { return (project, 3, index) }
            if label.contains(q) || (!machine.isEmpty && machine.contains(q)) || directory.contains(q) {
                return (project, 4, index)
            }
            return nil
        }

        return scored
            .sorted { a, b in
                if a.rank != b.rank { return a.rank < b.rank }
                if a.project.name.count != b.project.name.count {
                    return a.project.name.count < b.project.name.count
                }
                let cmp = a.project.name.localizedCaseInsensitiveCompare(b.project.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.index < b.index
            }
            .prefix(limit)
            .map(\.project)
    }

    private static func normalize(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

// MARK: - Floating Autocomplete Popup View

public final class ChatableInlineMenuView: NSView {
    public var onSelect: ((ChatableAutocompleteItem) -> Void)?
    public var machineColorProvider: ((UUID?, String?) -> NSColor)?

    public private(set) var items: [ChatableAutocompleteItem] = []
    public private(set) var highlightedIndex: Int = 0
    private var rowViews: [ChatableInlineRowView] = []
    private let stack = NSStackView()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        shadow = {
            let s = NSShadow()
            s.shadowBlurRadius = 14
            s.shadowOffset = NSSize(width: 0, height: -4)
            s.shadowColor = NSColor.black.withAlphaComponent(0.22)
            return s
        }()

        setAccessibilityRole(.menu)
        setAccessibilityLabel("Suggestions Chatable")
        setAccessibilityIdentifier("chatable.inlineMenu")
        isHidden = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        refreshAppearance()
    }

    public required init?(coder: NSCoder) { nil }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    public func refreshAppearance() {
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        for (item, row) in zip(items, rowViews) {
            if case .project(let project) = item {
                row.updateMachineAccent(resolvedMachineColor(for: project))
            }
            row.refreshAppearance()
        }
    }

    public var highlightedItem: ChatableAutocompleteItem? {
        guard items.indices.contains(highlightedIndex) else { return nil }
        return items[highlightedIndex]
    }

    public func update(items newItems: [ChatableAutocompleteItem]) {
        self.items = newItems
        self.highlightedIndex = 0
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowViews.removeAll(keepingCapacity: true)

        for (idx, item) in newItems.enumerated() {
            let row: ChatableInlineRowView
            switch item {
            case .file:
                let icon = WorkspaceTheme.symbol("doc.text", size: 11.5, weight: .medium, color: WorkspaceTheme.accent) ?? NSImage()
                row = ChatableInlineRowView(leading: .icon(icon), title: item.title, subtitle: item.subtitle, machineAccent: nil)
            case .project(let project):
                let accent = resolvedMachineColor(for: project)
                row = ChatableInlineRowView(
                    leading: .machineDot(accent),
                    title: project.name,
                    subtitle: project.machineLabel,
                    machineAccent: accent
                )
                row.setAccessibilityIdentifier("chatable.inlineMenu.project.\(project.name)")
                if let machine = project.machineLabel {
                    row.setAccessibilityLabel("\(project.name), \(machine)")
                }
            case .slash(let cmd):
                let icon = WorkspaceTheme.symbol(cmd.symbol, size: 11.5, weight: .medium, color: WorkspaceTheme.accent) ?? NSImage()
                row = ChatableInlineRowView(leading: .icon(icon), title: item.title, subtitle: item.subtitle, machineAccent: nil)
            }
            row.isHighlightedRow = (idx == 0)
            row.onHover = { [weak self] in self?.setHighlightedIndex(idx) }
            row.onClick = { [weak self] in self?.onSelect?(item) }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            rowViews.append(row)
        }
        isHidden = newItems.isEmpty
    }

    public func dismiss() {
        items = []
        highlightedIndex = 0
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowViews.removeAll(keepingCapacity: true)
        isHidden = true
    }

    public func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        let count = items.count
        let next = ((highlightedIndex + delta) % count + count) % count
        setHighlightedIndex(next)
    }

    private func setHighlightedIndex(_ index: Int) {
        guard items.indices.contains(index) else { return }
        highlightedIndex = index
        for (idx, row) in rowViews.enumerated() {
            row.isHighlightedRow = (idx == index)
        }
    }

    private func resolvedMachineColor(for project: ChatableProjectMention) -> NSColor {
        machineColorProvider?(project.connectionID, project.connectionName)
            ?? WorkspaceMachineAccent.color(
                forConnectionID: project.connectionID,
                name: project.connectionName,
                in: []
            )
    }
}

private final class ChatableInlineRowView: NSView {
    enum Leading {
        case icon(NSImage)
        case machineDot(NSColor)
    }

    var onHover: (() -> Void)?
    var onClick: (() -> Void)?
    var isHighlightedRow = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private var machineAccent: NSColor?
    private var dotView: NSView?
    private var subtitleLabel: NSTextField?

    override var acceptsFirstResponder: Bool { false }

    init(leading: Leading, title: String, subtitle: String?, machineAccent: NSColor?) {
        self.machineAccent = machineAccent
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        switch leading {
        case .icon(let icon):
            let iconView = NSImageView(image: icon)
            iconView.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(iconView)
        case .machineDot(let color):
            let dotContainer = NSView()
            dotContainer.translatesAutoresizingMaskIntoConstraints = false
            dotContainer.setContentHuggingPriority(.required, for: .horizontal)
            let dot = NSView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3.5
            WorkspaceTheme.fill(dot, color: color)
            dotContainer.addSubview(dot)
            NSLayoutConstraint.activate([
                dotContainer.widthAnchor.constraint(equalToConstant: 12),
                dotContainer.heightAnchor.constraint(equalToConstant: 12),
                dot.widthAnchor.constraint(equalToConstant: 7),
                dot.heightAnchor.constraint(equalToConstant: 7),
                dot.centerXAnchor.constraint(equalTo: dotContainer.centerXAnchor),
                dot.centerYAnchor.constraint(equalTo: dotContainer.centerYAnchor),
            ])
            dotView = dot
            row.addArrangedSubview(dotContainer)
        }

        let titleLabel = WorkspaceTheme.label(title, size: 12.5, color: WorkspaceTheme.text, weight: .medium)
        titleLabel.lineBreakMode = machineAccent != nil ? .byTruncatingTail : .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        row.addArrangedSubview(titleLabel)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(spacer)

        if let subtitle, !subtitle.isEmpty {
            let subColor = machineAccent.map {
                WorkspaceMachineAccent.tintedBorder(accent: $0, nightAlpha: 0.88, dayAlpha: 0.85)
            } ?? WorkspaceTheme.muted
            let subWeight: NSFont.Weight = machineAccent != nil ? .medium : .regular
            let subLabel = WorkspaceTheme.label(subtitle, size: 11, color: subColor, weight: subWeight)
            subLabel.lineBreakMode = .byTruncatingMiddle
            subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            subtitleLabel = subLabel
            row.addArrangedSubview(subLabel)
        }

        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func updateMachineAccent(_ color: NSColor) {
        machineAccent = color
        if let dotView {
            WorkspaceTheme.fill(dotView, color: color)
        }
        if let subtitleLabel {
            subtitleLabel.textColor = WorkspaceMachineAccent.tintedBorder(accent: color, nightAlpha: 0.88, dayAlpha: 0.85)
        }
        needsDisplay = true
    }

    func refreshAppearance() {
        if let machineAccent {
            updateMachineAccent(machineAccent)
        } else {
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        )
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { onHover?() }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        guard isHighlightedRow else { return }
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        if let machineAccent {
            WorkspaceMachineAccent.tintedSurface(
                base: WorkspaceTheme.selected,
                accent: machineAccent,
                nightFraction: 0.16,
                dayFraction: 0.12
            ).setFill()
            path.fill()
            WorkspaceMachineAccent.tintedBorder(
                accent: machineAccent,
                nightAlpha: 0.34,
                dayAlpha: 0.28
            ).setStroke()
            path.lineWidth = 1
            path.stroke()
        } else {
            WorkspaceTheme.selected.setFill()
            path.fill()
        }
    }
}
