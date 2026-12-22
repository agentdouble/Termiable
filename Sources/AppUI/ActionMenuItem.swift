import AppKit

/// Menu item that carries its own action, so an open menu never depends on the view that built it.
public final class ActionMenuItem: NSMenuItem, NSMenuItemValidation {
    private let handler: () -> Void
    private let allowed: Bool

    public init(_ title: String, isEnabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        allowed = isEnabled
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        self.isEnabled = isEnabled
    }

    public required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { allowed }

    @objc public func run() { handler() }
}
