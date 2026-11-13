import AppKit

final class ConnectionsSettingsView: NSStackView {
    var read: () -> [SSHConnection] = { [] }
    var onSave: ((SSHConnection) throws -> Void)?
    var onRemove: ((UUID) throws -> Void)?
    private var connections: [SSHConnection] = []
    private let status = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private let queue = DispatchQueue(label: "Termish.SSH.Settings", qos: .userInitiated)
    private var busy = false

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 18
        edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
    }

    required init?(coder: NSCoder) { nil }

    func reload() {
        arrangedSubviews.forEach { removeArrangedSubview($0); $0.removeFromSuperview() }
        connections = read()
        var rows: [NSView] = []
        for (index, connection) in connections.enumerated() {
            let test = WorkspaceButton(symbol: "bolt.horizontal", help: "Test \(connection.name)", title: "Test")
            let edit = WorkspaceButton(symbol: "pencil", help: "Edit \(connection.name)")
            let remove = WorkspaceButton(symbol: "trash", help: "Remove \(connection.name)")
            for (button, action) in [(test, #selector(testConnection(_:))), (edit, #selector(editConnection(_:))), (remove, #selector(removeConnection(_:)))] {
                button.target = self; button.action = action; button.tag = index
            }
            let controls = NSStackView(views: [test, edit, remove])
            controls.spacing = 6
            rows.append(SettingsLayout.row(connection.name, controls))
        }
        let add = WorkspaceButton(symbol: "plus", help: "Add Connection", title: "Add Connection")
        add.target = self; add.action = #selector(addConnection)
        rows.append(SettingsLayout.wide(add))
        let section = SettingsLayout.section("SSH", rows: rows, footer: status)
        status.maximumNumberOfLines = 5
        status.lineBreakMode = .byWordWrapping
        addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    @objc private func addConnection() {
        edit(SSHConnection(name: "", host: ""))
    }

    @objc private func editConnection(_ sender: NSButton) { edit(connections[sender.tag]) }

    private func edit(_ connection: SSHConnection) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = connections.contains { $0.id == connection.id } ? "Edit Connection" : "Add Connection"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let values = [connection.name, connection.host, connection.user, String(connection.port),
                      connection.identityFile, connection.projectsRoot]
        let labels = ["Name", "Host or SSH alias", "User", "Port", "SSH key (optional)", "Projects folder"]
        let fields = values.map { NSTextField(string: $0) }
        let grid = NSGridView(views: zip(labels, fields).map { label, field in
            field.font = WorkspaceTheme.mono(12)
            field.setAccessibilityLabel(label)
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
            return [NSTextField(labelWithString: label), field]
        })
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        alert.accessoryView = grid
        alert.window.initialFirstResponder = fields[0]
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            var updated = connection
            updated.name = fields[0].stringValue
            updated.host = fields[1].stringValue
            updated.user = fields[2].stringValue
            updated.port = Int(fields[3].stringValue) ?? 0
            updated.identityFile = fields[4].stringValue
            updated.projectsRoot = fields[5].stringValue
            do {
                try onSave?(updated.validated())
                status.stringValue = ""
                reload()
            } catch {
                status.stringValue = error.localizedDescription
                // Keep every entered value when validation fails.
                edit(updated)
            }
        }
    }

    @objc private func removeConnection(_ sender: NSButton) {
        do { try onRemove?(connections[sender.tag].id); reload(); status.stringValue = "" }
        catch { status.stringValue = error.localizedDescription }
    }

    @objc private func testConnection(_ sender: NSButton) {
        guard !busy else { return }
        busy = true
        let connection = connections[sender.tag]
        status.stringValue = "Connecting to \(connection.name)…"
        queue.async { [weak self] in
            let result = Result { try RemoteExecution.probe(connection) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                busy = false
                switch result {
                case .success(let host): status.stringValue = "\(connection.name) · Connected to \(host)."
                case .failure(let error): status.stringValue = error.localizedDescription
                }
            }
        }
    }
}
