import AppUI
import AppKit

public final class ConnectionsSettingsView: NSStackView {
    public var read: () -> [SSHConnection] = { [] }
    public var onSave: ((SSHConnection) throws -> Void)?
    public var onRemove: ((UUID) throws -> Void)?
    private var connections: [SSHConnection] = []
    private let status = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private let queue = DispatchQueue(label: "Mimpli.SSH.Settings", qos: .userInitiated)
    private var busy = false
    private var editor: SSHConnectionEditor?

    public init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 18
        edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
    }

    public required init?(coder: NSCoder) { nil }

    public func reload() {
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
        let editor = SSHConnectionEditor(connection: connection, editing: connections.contains { $0.id == connection.id }) { [weak self] updated in
            guard let self, let onSave else { throw RemoteFailure("The workspace is read-only.") }
            try onSave(updated)
            status.stringValue = ""
            reload()
        }
        self.editor = editor
        editor.begin(for: window) { [weak self] in self?.editor = nil }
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
