import AppUI
import AppKit

public final class ConnectionsSettingsView: NSStackView {
    private enum TestState {
        case running, connected, failed(String)
    }

    public var read: () -> [SSHConnection] = { [] }
    public var onSave: ((SSHConnection) throws -> Void)?
    public var onRemove: ((UUID) throws -> Void)?
    private var connections: [SSHConnection] = []
    private var tests: [UUID: TestState] = [:]
    private let status = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.attention)
    private let queue = DispatchQueue(label: "Mimpli.SSH.Settings", qos: .userInitiated, attributes: .concurrent)
    private var editor: SSHConnectionEditor?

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

    public func reload() {
        arrangedSubviews.forEach { removeArrangedSubview($0); $0.removeFromSuperview() }
        connections = read()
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
        let test = WorkspaceButton("Tester")
        test.setAccessibilityLabel("Tester \(connection.name)")
        test.action = #selector(testConnection(_:))
        switch tests[connection.id] {
        case .running:
            state.stringValue = "Connexion…"
            test.isEnabled = false
        case .connected: state.stringValue = "Connecté"
        case .failed(let message):
            state.stringValue = "Échec"
            state.textColor = WorkspaceTheme.attention
            state.toolTip = message
        case nil: break
        }
        let edit = WorkspaceButton("Modifier…")
        edit.setAccessibilityLabel("Modifier \(connection.name)")
        edit.action = #selector(editConnection(_:))
        for button in [test, edit] { button.target = self; button.tag = index }

        let identity = NSStackView(views: [badge, name, state])
        identity.spacing = 12
        let controls = NSStackView(views: [test, edit])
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

    @objc private func addConnection() {
        edit(SSHConnection(name: "", host: ""))
    }

    @objc private func editConnection(_ sender: NSButton) { edit(connections[sender.tag]) }

    private func edit(_ connection: SSHConnection) {
        guard let window, window.attachedSheet == nil else { return }
        let editor = SSHConnectionEditor(connection: connection, editing: connections.contains { $0.id == connection.id }) { [weak self] updated in
            guard let self, let onSave else { throw RemoteFailure("L’espace de travail est en lecture seule.") }
            try onSave(updated)
            tests[updated.id] = nil
            show("")
        }
        self.editor = editor
        editor.begin(for: window) { [weak self] wantsRemoval in
            self?.editor = nil
            // The form has to leave the window before the question can take its place.
            if wantsRemoval { DispatchQueue.main.async { self?.confirmRemoval(of: connection) } }
        }
    }

    private func confirmRemoval(of connection: SSHConnection) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Supprimer la connexion « \(connection.name) » ?"
        alert.informativeText = "Rien n’est modifié sur la machine distante."
        let remove = alert.addButton(withTitle: "Supprimer la connexion")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: "Annuler")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do { try onRemove?(connection.id); tests[connection.id] = nil; show("") }
            catch { show(error.localizedDescription) }
        }
    }

    @objc private func testConnection(_ sender: NSButton) {
        let connection = connections[sender.tag]
        if case .running = tests[connection.id] { return }
        tests[connection.id] = .running
        show("")
        queue.async { [weak self] in
            let result = Result { try RemoteExecution.probe(connection) }
            DispatchQueue.main.async { [weak self] in
                guard let self, connections.contains(connection) else { return }
                switch result {
                case .success:
                    tests[connection.id] = .connected
                    show("")
                case .failure(let error):
                    tests[connection.id] = .failed(error.localizedDescription)
                    show("\(connection.name) : \(error.localizedDescription)")
                }
            }
        }
    }
}
