import AppKit

/// Asks for the exact identifier of a model too new for the lists.
@MainActor enum ChatableCustomModelPrompt {
    /// Replaced by tests, which cannot answer a dialog.
    static var ask: () -> String? = {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "claude-opus-5-6"
        field.setAccessibilityIdentifier("chatable.customModel.identifier")
        let alert = NSAlert()
        alert.messageText = "Identifiant du modèle"
        alert.accessoryView = field
        alert.addButton(withTitle: "Utiliser")
        alert.addButton(withTitle: "Annuler")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    /// `nil` unless the text can be an identifier: it goes to a command line, never as an option.
    nonisolated static func identifier(_ text: String) -> String? {
        let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"^[A-Za-z0-9][A-Za-z0-9._:/\[\]@-]{0,127}$"#
        return id.range(of: pattern, options: .regularExpression) == nil ? nil : id
    }
}
