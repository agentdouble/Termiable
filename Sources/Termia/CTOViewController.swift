import AppKit

/// The dedicated CTO page: its conversation fills the detail area, its sidebar replaces the project tree.
final class CTOViewController: NSViewController {
    let sidebar = CTOSidebarView()
    private(set) var chat: ChatableView?
    private var headerInset: CGFloat = 0

    override func loadView() { view = NSView() }

    func show(_ chat: ChatableView) {
        _ = view
        guard self.chat !== chat || chat.superview !== view else { return }
        self.chat?.removeFromSuperview()
        self.chat = chat
        chat.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(chat)
        NSLayoutConstraint.activate([
            chat.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            chat.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            chat.topAnchor.constraint(equalTo: view.topAnchor),
            chat.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        chat.setHeaderInset(headerInset)
    }

    func setHeaderInset(_ inset: CGFloat) {
        headerInset = inset
        chat?.setHeaderInset(inset)
    }
}
