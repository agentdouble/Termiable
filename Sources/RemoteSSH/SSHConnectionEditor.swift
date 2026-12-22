import AppUI
import AppKit

/// Keeps validation and persistence errors in the form, before ending its sheet.
public final class SSHConnectionEditor: NSObject {
    private let alert = NSAlert()
    private let connection: SSHConnection
    private let fields: [NSTextField]
    private let error = NSTextField(wrappingLabelWithString: "")
    private let onSave: (SSHConnection) throws -> Void

    public init(connection: SSHConnection, editing: Bool, onSave: @escaping (SSHConnection) throws -> Void) {
        self.connection = connection
        self.onSave = onSave
        fields = [connection.name, connection.host, connection.user, String(connection.port),
                  connection.identityFile, connection.projectsRoot].map { NSTextField(string: $0) }
        super.init()

        alert.messageText = editing ? "Modifier la connexion" : "Ajouter une connexion"
        let save = alert.addButton(withTitle: "Enregistrer")
        save.target = self
        save.action = #selector(saveConnection)
        alert.addButton(withTitle: "Annuler")
        if editing {
            alert.addButton(withTitle: "Supprimer…").hasDestructiveAction = true
        }

        let labels = ["Nom", "Hôte ou alias SSH", "Utilisateur", "Port", "Clé SSH (facultative)", "Dossier des projets"]
        let grid = NSGridView(views: zip(labels, fields).map { label, field in
            field.font = WorkspaceTheme.mono(12)
            field.setAccessibilityLabel(label)
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
            return [NSTextField(labelWithString: label), field]
        })
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing

        // NSAlert sizes its accessory from its frame, before laying out the grid.
        // Give it a concrete size and reserve room for inline validation.
        let size = grid.fittingSize
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: size.width, height: size.height + 46))
        grid.frame = NSRect(origin: NSPoint(x: 0, y: 46), size: size)
        error.frame = NSRect(x: 0, y: 0, width: size.width, height: 36)
        error.font = .systemFont(ofSize: 12)
        error.textColor = .systemRed
        error.maximumNumberOfLines = 2
        accessory.addSubview(grid)
        accessory.addSubview(error)
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = fields[0]
    }

    /// `onClose` tells whether the user asked to remove the connection.
    public func begin(for window: NSWindow, onClose: @escaping (Bool) -> Void) {
        alert.beginSheetModal(for: window) { onClose($0 == .alertThirdButtonReturn) }
    }

    @objc private func saveConnection() {
        var updated = connection
        updated.name = fields[0].stringValue
        updated.host = fields[1].stringValue
        updated.user = fields[2].stringValue
        updated.port = Int(fields[3].stringValue) ?? 0
        updated.identityFile = fields[4].stringValue
        updated.projectsRoot = fields[5].stringValue
        do {
            try onSave(updated.validated())
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
        } catch {
            self.error.stringValue = error.localizedDescription
        }
    }
}
