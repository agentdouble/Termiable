import AppKit

public extension NSAlert {
    /// AppKit binds Escape by itself only to a button titled "Cancel".
    @discardableResult
    func addCancelButton() -> NSButton {
        let button = addButton(withTitle: "Annuler")
        button.keyEquivalent = "\u{1b}"
        return button
    }
}
