import AppKit

final class WorkspaceWindow: NSWindowController, NSWindowDelegate {
    let workspace: WorkspaceController

    init(settings: TermiaSettings, openSettings: @escaping () -> Void) {
        workspace = WorkspaceController(settings: settings)
        let root = FramedWorkspace(content: workspace, size: NSSize(width: 1040, height: 640),
                                   title: "Termia", openSettings: openSettings)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.contentViewController = root
        window.title = "Termia"
        FramedWorkspace.style(window)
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
    private let barTitle: String
    private let openSettings: (() -> Void)?

    init(content: NSViewController, size: NSSize, title: String, openSettings: (() -> Void)? = nil) {
        contentController = content
        self.size = size
        barTitle = title
        self.openSettings = openSettings
        super.init(nibName: nil, bundle: nil)
    }

    static func style(_ window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: size))
        let bar = WorkspaceBar(title: barTitle, showWindowControls: openSettings != nil)
        addChild(contentController)
        let content = contentController.view
        for child in [bar, content] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.topAnchor.constraint(equalTo: view.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 36),
            content.topAnchor.constraint(equalTo: bar.bottomAnchor),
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

private final class WorkspaceBar: NSView {
    init(title windowTitle: String, showWindowControls: Bool) {
        super.init(frame: .zero)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.chrome)
        let glyph = WorkspaceTheme.label(">_", size: 13, color: WorkspaceTheme.accent, weight: .semibold)
        let title = WorkspaceTheme.label(windowTitle, size: 12, weight: .semibold)
        let minimize = button("−", label: "Minimize Window", action: #selector(minimizeWindow))
        let zoom = button("□", label: "Zoom Window", action: #selector(zoomWindow))
        let close = button("×", label: "Hide Window", action: #selector(hideWindow))
        let controls = NSStackView(views: showWindowControls ? [minimize, zoom, close] : [close])
        controls.spacing = 2
        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        for child in [glyph, title, controls, divider] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 9),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            controls.centerYAnchor.constraint(equalTo: centerYAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.zoom(nil) }
        else { window?.performDrag(with: event) }
    }

    private func button(_ title: String, label: String, action: Selector) -> WorkspaceButton {
        let button = WorkspaceButton(title, compact: true)
        button.setAccessibilityLabel(label)
        button.toolTip = label
        button.target = self
        button.action = action
        return button
    }

    @objc private func minimizeWindow() { window?.miniaturize(nil) }
    @objc private func zoomWindow() { window?.zoom(nil) }
    @objc private func hideWindow() { window?.orderOut(nil) }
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
