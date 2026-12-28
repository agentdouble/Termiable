import AppUI
import AppKit

public final class ConnectionsSettingsView: NSStackView {
    public typealias ProbeHandler = (SSHConnection, SubprocessCancellation) throws -> String

    private enum TestState {
        case running, connected, cancelled, failed(String)
    }

    public var read: () -> [SSHConnection] = { [] }
    public var onSave: ((SSHConnection) throws -> Void)?
    public var onRemove: ((UUID) throws -> Void)?
    public var describeRemoval: ((SSHConnection) -> String)?
    public var probe: ProbeHandler = { try RemoteExecution.probe($0, cancellation: $1) }

    private var connections: [SSHConnection] = []
    private var tests: [UUID: TestState] = [:]
    private var testCancellations: [UUID: SubprocessCancellation] = [:]
    private var testTokens: [UUID: UUID] = [:]
    private let status = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.attention)
    private let queue = DispatchQueue(label: "Mimpli.SSH.Settings", qos: .userInitiated, attributes: .concurrent)
    private var editor: SSHConnectionEditor?
    private var pendingRemovalObserver: NSObjectProtocol?

    public init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 12
        detachesHiddenViews = true
        status.maximumNumberOfLines = 5
        status.lineBreakMode = .byWordWrapping
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        for cancellation in testCancellations.values {
            cancellation.cancel()
        }
        if let pendingRemovalObserver {
            NotificationCenter.default.removeObserver(pendingRemovalObserver)
        }
    }

    public func reload() {
        arrangedSubviews.forEach { removeArrangedSubview($0); $0.removeFromSuperview() }
        connections = read()
        let activeIDs = Set(connections.map(\.id))
        for staleID in Array(testCancellations.keys) where !activeIDs.contains(staleID) {
            cancelTest(for: staleID, updateState: false)
        }
        if !connections.isEmpty {
            let section = SettingsLayout.section(rows: connections.enumerated().map { row(for: $1, at: $0) })
            addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        status.isHidden = status.stringValue.isEmpty
        addArrangedSubview(status)
        let add = WorkspaceButton("Ajouter une connexion…")
        add.target = self
        add.action = #selector(addConnection)
        addArrangedSubview(add)
    }

    private func row(for connection: SSHConnection, at index: Int) -> NSView {
        let badge = NSView()
        WorkspaceTheme.setBorder(badge, color: WorkspaceMachineAccent.color(for: connection.id, in: connections))
        badge.layer?.borderWidth = 1
        badge.layer?.cornerRadius = 7
        let monogram = WorkspaceTheme.label(WorkspaceMachineAccent.monogram(for: connection.name), size: 11, weight: .semibold)
        monogram.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(monogram)
        let name = WorkspaceTheme.label(connection.name, size: 13, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let state = WorkspaceTheme.label("", size: 12.5, color: WorkspaceTheme.muted)
        state.lineBreakMode = .byTruncatingTail
        state.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(200), for: .horizontal)

        let isRunning: Bool
        switch tests[connection.id] {
        case .running:
            isRunning = true
            state.stringValue = "Connexion…"
        case .connected:
            isRunning = false
            state.stringValue = "Connecté"
        case .cancelled:
            isRunning = false
            state.stringValue = "Annulé"
        case .failed(let message):
            isRunning = false
            state.stringValue = "Échec"
            state.textColor = WorkspaceTheme.attention
            state.toolTip = message
        case nil:
            isRunning = false
        }

        let test = WorkspaceButton(isRunning ? "Annuler" : "Tester")
        test.setAccessibilityLabel(isRunning ? "Annuler le test de \(connection.name)" : "Tester \(connection.name)")
        test.action = isRunning ? #selector(cancelConnectionTest(_:)) : #selector(testConnection(_:))

        let edit = WorkspaceButton("Modifier…")
        edit.setAccessibilityLabel("Modifier \(connection.name)")
        edit.action = #selector(editConnection(_:))

        let remove = WorkspaceButton("Supprimer…")
        remove.setAccessibilityLabel("Supprimer \(connection.name)")
        remove.action = #selector(removeConnection(_:))

        for button in [test, edit, remove] {
            button.target = self
            button.tag = index
        }

        let identity = NSStackView(views: [badge, name, state])
        identity.spacing = 12
        let controls = NSStackView(views: [test, edit, remove])
        controls.spacing = 8
        let row = NSView()
        for child in [identity, controls] {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
            child.centerYAnchor.constraint(equalTo: row.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 56),
            badge.widthAnchor.constraint(equalToConstant: 30),
            badge.heightAnchor.constraint(equalToConstant: 30),
            monogram.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            monogram.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            identity.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: SettingsLayout.inset),
            identity.trailingAnchor.constraint(lessThanOrEqualTo: controls.leadingAnchor, constant: -12),
            controls.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -SettingsLayout.inset + 4),
        ])
        return row
    }

    private func show(_ message: String) {
        status.stringValue = message
        reload()
    }

    private func connection(for sender: NSButton) -> SSHConnection? {
        guard connections.indices.contains(sender.tag) else { return nil }
        return connections[sender.tag]
    }

    private func cancelTest(for id: UUID, updateState: Bool) {
        testTokens.removeValue(forKey: id)
        if let active = testCancellations.removeValue(forKey: id) {
            active.cancel()
        }
        if updateState {
            tests[id] = .cancelled
        } else {
            tests[id] = nil
        }
    }

    @objc private func addConnection() {
        edit(SSHConnection(name: "", host: ""))
    }

    @objc private func editConnection(_ sender: NSButton) {
        guard let connection = connection(for: sender) else { return }
        edit(connection)
    }

    @objc private func removeConnection(_ sender: NSButton) {
        guard let connection = connection(for: sender) else { return }
        confirmRemoval(of: connection)
    }

    private func edit(_ connection: SSHConnection) {
        guard let window, window.attachedSheet == nil else { return }
        let editing = connections.contains { $0.id == connection.id }
        let editor = SSHConnectionEditor(connection: connection, editing: editing, probe: probe) { [weak self] updated in
            guard let self, let onSave else { throw RemoteFailure("L’espace de travail est en lecture seule.") }
            self.cancelTest(for: updated.id, updateState: false)
            try onSave(updated)
            self.tests[updated.id] = nil
            self.show("")
        }
        self.editor = editor
        editor.begin(for: window) { [weak self] wantsRemoval in
            guard let self else { return }
            self.editor = nil
            guard wantsRemoval else { return }
            self.scheduleRemovalConfirmation(of: connection, on: window)
        }
    }

    /// Presents the confirmation sheet reliably even if AppKit has not yet cleared `attachedSheet`
    /// on the turn immediately following the editor sheet's completion callback.
    private func scheduleRemovalConfirmation(of connection: SSHConnection, on window: NSWindow) {
        if let pendingRemovalObserver {
            NotificationCenter.default.removeObserver(pendingRemovalObserver)
            self.pendingRemovalObserver = nil
        }
        if window.attachedSheet == nil {
            DispatchQueue.main.async { [weak self] in
                self?.confirmRemoval(of: connection)
            }
            return
        }
        pendingRemovalObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if let observer = self.pendingRemovalObserver {
                NotificationCenter.default.removeObserver(observer)
                self.pendingRemovalObserver = nil
            }
            DispatchQueue.main.async { [weak self] in
                self?.confirmRemoval(of: connection)
            }
        }
    }

    public func confirmRemoval(of connection: SSHConnection) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Supprimer la machine « \(connection.name) » ?"
        alert.informativeText = describeRemoval?(connection)
            ?? "Aucun fichier ne sera supprimé sur la machine distante. Vos clés et votre configuration SSH ne seront pas modifiées."
        let remove = alert.addButton(withTitle: "Supprimer la machine")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addCancelButton()
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do {
                guard let onRemove = self.onRemove else {
                    throw RemoteFailure("L’espace de travail est en lecture seule.")
                }
                self.cancelTest(for: connection.id, updateState: false)
                try onRemove(connection.id)
                self.tests[connection.id] = nil
                self.show("")
            } catch {
                self.show(error.localizedDescription)
            }
        }
    }

    @objc private func cancelConnectionTest(_ sender: NSButton) {
        guard let connection = connection(for: sender) else { return }
        cancelTest(for: connection.id, updateState: true)
        show("")
    }

    @objc private func testConnection(_ sender: NSButton) {
        guard let connection = connection(for: sender) else { return }
        if case .running = tests[connection.id] { return }
        let token = UUID()
        let cancellation = SubprocessCancellation()
        testTokens[connection.id] = token
        testCancellations[connection.id] = cancellation
        tests[connection.id] = .running
        show("")
        let probeHandler = probe
        queue.async { [weak self] in
            let result = Result { try probeHandler(connection, cancellation) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.testTokens[connection.id] == token else { return }
                self.testTokens.removeValue(forKey: connection.id)
                self.testCancellations.removeValue(forKey: connection.id)
                guard self.connections.contains(connection) else { return }
                switch result {
                case .success:
                    self.tests[connection.id] = .connected
                    self.show("")
                case .failure(let error):
                    if let remote = error as? RemoteFailure, remote.isCancelled {
                        self.tests[connection.id] = .cancelled
                        self.show("")
                    } else {
                        self.tests[connection.id] = .failed(error.localizedDescription)
                        self.show("\(connection.name) : \(error.localizedDescription)")
                    }
                }
            }
        }
    }
}
