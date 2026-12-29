import AppKit
import AppUI
import RemoteSSH

/// Validation outcome for the quick blank-project creation form.
enum QuickNewProjectValidation: Equatable {
    case empty
    case valid(fullPath: String, displayPath: String)
    case invalidName(String)
    case invalidParent(String)
    case alreadyExists(String)

    var isValid: Bool {
        if case .valid = self { return true }
        return false
    }

    var errorMessage: String? {
        switch self {
        case .empty, .valid: return nil
        case .invalidName(let message), .invalidParent(let message), .alreadyExists(let message):
            return message
        }
    }
}

/// Pure validation & path-preview helper for creating a blank project locally or over SSH.
enum QuickNewProjectValidator {
    static func validate(
        name input: String,
        parentPath: String,
        connection: SSHConnection?,
        fileManager: FileManager = .default
    ) -> QuickNewProjectValidation {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .empty }

        if let connection {
            let root = connection.projectsRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            let isWindows = RemotePath.isWindowsPath(root)
            do {
                try RemotePath.validateFolderName(name, windows: isWindows)
            } catch {
                return .invalidName(error.localizedDescription)
            }
            let joined = joinRemotePath(root: root, name: name)
            return .valid(fullPath: joined, displayPath: joined)
        }

        guard name != ".",
              name != "..",
              !name.contains("/"),
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return .invalidName(ProjectDirectories.Failure.invalidName.localizedDescription)
        }

        let rootURL: URL
        do {
            rootURL = try ProjectDirectories.root(parentPath)
        } catch {
            return .invalidParent(error.localizedDescription)
        }

        let targetURL = rootURL.appendingPathComponent(name, isDirectory: true)
        if fileManager.fileExists(atPath: targetURL.path) {
            return .alreadyExists("Un dossier portant ce nom existe déjà à cet emplacement.")
        }

        let display = (targetURL.path as NSString).abbreviatingWithTildeInPath
        return .valid(fullPath: targetURL.path, displayPath: display)
    }

    static func previewPath(name input: String, parentPath: String, connection: SSHConnection?) -> String {
        let trimmedName = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let connection {
            let root = connection.projectsRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            return joinRemotePath(root: root, name: trimmedName.isEmpty ? "…" : trimmedName)
        }
        let displayParent = abbreviateLocalParent(parentPath)
        if displayParent.hasSuffix("/") {
            return displayParent + (trimmedName.isEmpty ? "…" : trimmedName)
        }
        return "\(displayParent)/\(trimmedName.isEmpty ? "…" : trimmedName)"
    }

    static func abbreviateLocalParent(_ parentPath: String) -> String {
        let trimmed = parentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return TermiaSettings.defaultRoot }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
        return (standardized as NSString).abbreviatingWithTildeInPath
    }

    static func joinRemotePath(root: String, name: String) -> String {
        let trimmedRoot = root.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRoot.isEmpty else { return name }
        let separator = RemotePath.isWindowsPath(trimmedRoot) && !trimmedRoot.contains("/") ? "\\" : "/"
        if trimmedRoot.hasSuffix("/") || trimmedRoot.hasSuffix("\\") {
            return trimmedRoot + name
        }
        return trimmedRoot + separator + name
    }
}

/// Lightweight, single-step native sheet to create a blank project folder and register it immediately.
final class QuickNewProjectSheet: NSWindowController, NSTextFieldDelegate {
    struct Request: Equatable {
        let name: String
        let localParentPath: String
        let connection: SSHConnection?
    }

    let nameField = NSTextField()
    let machinePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let parentPathLabel = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    let browseButton = WorkspaceButton("Parcourir…")
    let previewIcon = NSImageView()
    let previewLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted)
    let cancelButton = WorkspaceButton("Annuler")
    let createButton = WorkspaceButton("Créer", emphasized: true)

    private let connections: [SSHConnection]
    private let allowsMachineSelection: Bool
    private let fileManager: FileManager
    private(set) var selectedConnection: SSHConnection?
    private(set) var localParentPath: String
    private(set) var validation: QuickNewProjectValidation = .empty

    var onCreate: ((Request) -> Void)?
    var onClose: (() -> Void)?

    init(
        initialParentPath: String,
        connections: [SSHConnection] = [],
        selectedConnection: SSHConnection? = nil,
        allowsMachineSelection: Bool = true,
        fileManager: FileManager = .default
    ) {
        self.localParentPath = initialParentPath
        self.connections = connections
        self.selectedConnection = selectedConnection
        self.allowsMachineSelection = allowsMachineSelection && !connections.isEmpty
        self.fileManager = fileManager

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 214),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Nouveau projet vierge"
        window.isReleasedWhenClosed = false
        WorkspaceTheme.style(window, titleBar: WorkspaceTheme.sidebar, fullHeight: true)
        super.init(window: window)

        buildUI(in: window)
        refreshState()
    }

    required init?(coder: NSCoder) { nil }

    func present(on parent: NSWindow) {
        guard let window else { return }
        parent.beginSheet(window)
        window.makeFirstResponder(nameField)
    }

    func dismiss() {
        guard let window else { return }
        window.sheetParent?.endSheet(window)
        window.orderOut(nil)
        onClose?()
    }

    func setProjectName(_ value: String) {
        nameField.stringValue = value
        refreshState()
    }

    func setLocalParentPath(_ path: String) {
        localParentPath = path
        refreshState()
    }

    func selectConnection(_ connection: SSHConnection?) {
        selectedConnection = connection
        syncMachinePopupSelection()
        refreshState()
    }

    private func buildUI(in window: NSWindow) {
        guard let content = window.contentView else { return }
        WorkspaceTheme.fill(content, color: WorkspaceTheme.sidebar)
        content.setAccessibilityIdentifier("quick-new-project.sheet")

        let titleLabel = WorkspaceTheme.label("Nouveau projet vierge", size: 14, color: WorkspaceTheme.text, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        // Name input field inside a clean architectural container.
        let fieldContainer = NSView()
        WorkspaceTheme.fill(fieldContainer, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(fieldContainer, color: WorkspaceTheme.border)
        fieldContainer.layer?.borderWidth = 1
        fieldContainer.layer?.cornerRadius = 7
        fieldContainer.translatesAutoresizingMaskIntoConstraints = false

        nameField.isBordered = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.font = WorkspaceTheme.mono(13)
        nameField.textColor = WorkspaceTheme.text
        nameField.placeholderAttributedString = NSAttributedString(
            string: "Nom du projet",
            attributes: [.font: WorkspaceTheme.mono(13), .foregroundColor: WorkspaceTheme.muted]
        )
        nameField.delegate = self
        nameField.target = self
        nameField.action = #selector(submit)
        nameField.setAccessibilityIdentifier("quick-new-project.name")
        nameField.setAccessibilityLabel("Nom du projet")
        nameField.translatesAutoresizingMaskIntoConstraints = false
        fieldContainer.addSubview(nameField)

        // Location / Machine row.
        let locationRow = NSStackView()
        locationRow.orientation = .horizontal
        locationRow.alignment = .centerY
        locationRow.spacing = 8
        locationRow.translatesAutoresizingMaskIntoConstraints = false

        let locationLabel = WorkspaceTheme.label("Emplacement", size: 12, color: WorkspaceTheme.muted, weight: .medium)
        locationLabel.setContentHuggingPriority(.required, for: .horizontal)

        machinePopup.controlSize = .small
        machinePopup.font = WorkspaceTheme.ui(12)
        machinePopup.target = self
        machinePopup.action = #selector(machineChanged)
        machinePopup.setAccessibilityIdentifier("quick-new-project.machine")
        machinePopup.setAccessibilityLabel("Machine")
        machinePopup.addItem(withTitle: "Ce Mac")
        for connection in connections {
            machinePopup.addItem(withTitle: connection.name)
        }
        syncMachinePopupSelection()
        machinePopup.isHidden = !allowsMachineSelection
        machinePopup.setContentHuggingPriority(.required, for: .horizontal)

        parentPathLabel.font = WorkspaceTheme.mono(11.5)
        parentPathLabel.lineBreakMode = .byTruncatingMiddle
        parentPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        parentPathLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        parentPathLabel.setAccessibilityIdentifier("quick-new-project.parent")

        browseButton.target = self
        browseButton.action = #selector(browseParentFolder)
        browseButton.setContentHuggingPriority(.required, for: .horizontal)
        browseButton.setAccessibilityIdentifier("quick-new-project.browse")

        locationRow.addArrangedSubview(locationLabel)
        locationRow.addArrangedSubview(machinePopup)
        locationRow.addArrangedSubview(parentPathLabel)
        locationRow.addArrangedSubview(browseButton)

        // Discrete path preview / validation row.
        let previewRow = NSStackView()
        previewRow.orientation = .horizontal
        previewRow.alignment = .centerY
        previewRow.spacing = 6
        previewRow.translatesAutoresizingMaskIntoConstraints = false

        previewIcon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        previewIcon.setContentHuggingPriority(.required, for: .horizontal)

        previewLabel.font = WorkspaceTheme.mono(11.5)
        previewLabel.lineBreakMode = .byTruncatingMiddle
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewLabel.setAccessibilityIdentifier("quick-new-project.preview")

        previewRow.addArrangedSubview(previewIcon)
        previewRow.addArrangedSubview(previewLabel)

        // Footer actions.
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.setAccessibilityIdentifier("quick-new-project.cancel")

        createButton.keyEquivalent = "\r"
        createButton.target = self
        createButton.action = #selector(submit)
        createButton.setAccessibilityIdentifier("quick-new-project.create")

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [spacer, cancelButton, createButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false

        let root = NSStackView(views: [titleLabel, fieldContainer, locationRow, previewRow, footer])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.setCustomSpacing(10, after: titleLabel)
        root.setCustomSpacing(10, after: fieldContainer)
        root.setCustomSpacing(14, after: previewRow)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),

            fieldContainer.widthAnchor.constraint(equalTo: root.widthAnchor),
            fieldContainer.heightAnchor.constraint(equalToConstant: 36),
            nameField.leadingAnchor.constraint(equalTo: fieldContainer.leadingAnchor, constant: 10),
            nameField.trailingAnchor.constraint(equalTo: fieldContainer.trailingAnchor, constant: -10),
            nameField.centerYAnchor.constraint(equalTo: fieldContainer.centerYAnchor),

            locationRow.widthAnchor.constraint(equalTo: root.widthAnchor),
            previewRow.widthAnchor.constraint(equalTo: root.widthAnchor),
            footer.widthAnchor.constraint(equalTo: root.widthAnchor),
            cancelButton.heightAnchor.constraint(equalToConstant: 28),
            createButton.heightAnchor.constraint(equalToConstant: 28),
            browseButton.heightAnchor.constraint(equalToConstant: 24),
        ])

        window.initialFirstResponder = nameField
    }

    private func syncMachinePopupSelection() {
        if let selectedConnection,
           let index = connections.firstIndex(where: { $0.id == selectedConnection.id }) {
            machinePopup.selectItem(at: index + 1)
        } else {
            machinePopup.selectItem(at: 0)
        }
    }

    func refreshState() {
        let isLocal = selectedConnection == nil
        browseButton.isHidden = !isLocal
        if let connection = selectedConnection {
            let root = connection.projectsRoot
            parentPathLabel.stringValue = root
            parentPathLabel.toolTip = "\(connection.name) · \(root)"
        } else {
            let abbreviated = QuickNewProjectValidator.abbreviateLocalParent(localParentPath)
            parentPathLabel.stringValue = abbreviated
            parentPathLabel.toolTip = (localParentPath as NSString).expandingTildeInPath
        }

        validation = QuickNewProjectValidator.validate(
            name: nameField.stringValue,
            parentPath: localParentPath,
            connection: selectedConnection,
            fileManager: fileManager
        )

        if let errorMessage = validation.errorMessage {
            previewIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            previewIcon.contentTintColor = WorkspaceTheme.attention
            previewLabel.textColor = WorkspaceTheme.attention
            previewLabel.font = WorkspaceTheme.ui(11.5)
            previewLabel.stringValue = errorMessage
            previewLabel.toolTip = errorMessage
        } else {
            let preview: String
            if case .valid(_, let displayPath) = validation {
                preview = displayPath
            } else {
                preview = QuickNewProjectValidator.previewPath(
                    name: nameField.stringValue,
                    parentPath: localParentPath,
                    connection: selectedConnection
                )
            }
            previewIcon.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
            previewIcon.contentTintColor = WorkspaceTheme.muted
            previewLabel.textColor = WorkspaceTheme.muted
            previewLabel.font = WorkspaceTheme.mono(11.5)
            previewLabel.stringValue = preview
            previewLabel.toolTip = preview
        }

        createButton.isEnabled = validation.isValid
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshState()
    }

    @objc private func machineChanged() {
        let index = machinePopup.indexOfSelectedItem - 1
        selectedConnection = connections.indices.contains(index) ? connections[index] : nil
        refreshState()
    }

    @objc private func browseParentFolder() {
        guard selectedConnection == nil, let window else { return }
        let panel = NSOpenPanel()
        panel.title = "Choisir le dossier parent"
        panel.prompt = "Choisir"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let expanded = (localParentPath as NSString).expandingTildeInPath
        panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.setLocalParentPath(url.path)
            self.window?.makeFirstResponder(self.nameField)
        }
    }

    @objc func submit() {
        refreshState()
        guard validation.isValid else { return }
        let trimmed = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = Request(name: trimmed, localParentPath: localParentPath, connection: selectedConnection)
        dismiss()
        onCreate?(request)
    }

    @objc private func cancel() {
        dismiss()
    }
}
