import AppKit

final class WorkspaceWindow: NSWindowController, NSWindowDelegate {
    let workspace: WorkspaceController

    init(settings: TermiaSettings, openSettings: @escaping () -> Void) {
        workspace = WorkspaceController(settings: settings)
        let size = NSSize(width: 1040, height: 640)
        let root = FramedWorkspace(content: workspace, size: size, openSettings: openSettings)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.contentViewController = root
        window.title = "Termia"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 640, height: 340)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

final class FramedWorkspace: NSViewController {
    private let contentController: NSViewController
    private let size: NSSize
    private let openSettings: (() -> Void)?

    init(content: NSViewController, size: NSSize, openSettings: (() -> Void)? = nil) {
        contentController = content
        self.size = size
        self.openSettings = openSettings
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: size))
        addChild(contentController)
        let content = contentController.view
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: view.topAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        if let openSettings {
            let footer = WorkspaceFooter(openSettings: openSettings)
            footer.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(footer)
            NSLayoutConstraint.activate([
                footer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                footer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                footer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                footer.heightAnchor.constraint(equalToConstant: 35),
                content.bottomAnchor.constraint(equalTo: footer.topAnchor),
            ])
        } else {
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor).isActive = true
        }
    }
}

private final class WorkspaceFooter: NSView {
    private let openSettings: () -> Void

    init(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
        super.init(frame: .zero)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.chrome)
        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        let button = WorkspaceButton("Settings")
        button.target = self
        button.action = #selector(showSettings)
        for child in [divider, button] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    @objc private func showSettings() { openSettings() }
}
