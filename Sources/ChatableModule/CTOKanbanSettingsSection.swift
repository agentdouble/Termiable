import AppKit
import AppUI

/// Kanban section of the CTO settings: the mode, then whether Factory Studio is there to receive tickets.
final class CTOKanbanSettingsController: NSViewController {
    var onChange: ((Bool) -> Void)?
    var onLayoutChange: (() -> Void)?

    let modeSwitch = NSSwitch()
    let statusLabel = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted, weight: .regular)
    let openButton = WorkspaceButton("Ouvrir")
    private lazy var statusRow = CTOSettingsRow.make("Factory Studio", CTOSettingsRow.line([statusLabel, openButton]))
    private let client: CTOFactoryStudioClient?
    private var isReachable: Bool?
    private var refresh: Task<Void, Never>?

    init(isEnabled: Bool, client: CTOFactoryStudioClient?) {
        self.client = client
        super.init(nibName: nil, bundle: nil)
        modeSwitch.state = isEnabled ? .on : .off
    }

    required init?(coder: NSCoder) { nil }

    deinit { refresh?.cancel() }

    override func loadView() {
        modeSwitch.controlSize = .small
        modeSwitch.toolTip = "CTO crée des tickets dans Factory Studio au lieu de lancer des workers"
        modeSwitch.setAccessibilityLabel("Mode Kanban (Factory Studio)")
        modeSwitch.setAccessibilityIdentifier("chatable.cto.kanban.mode")
        modeSwitch.target = self
        modeSwitch.action = #selector(modeChanged)
        openButton.setAccessibilityLabel("Ouvrir Factory Studio")
        openButton.setAccessibilityIdentifier("chatable.cto.kanban.open")
        openButton.target = self
        openButton.action = #selector(openFactoryStudio)

        let stack = NSStackView(views: [
            CTOSettingsRow.line([CTOSettingsRow.title("Mode Kanban"), NSView(), modeSwitch]),
            statusRow,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = CTOSettingsRow.spacing
        stack.detachesHiddenViews = true
        for row in stack.arrangedSubviews { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        view = stack
        render()
        checkFactoryStudio()
    }

    private func render() {
        statusRow.isHidden = modeSwitch.state == .off || isReachable == nil
        statusLabel.stringValue = isReachable == true ? "Ouvert" : "Fermé"
        openButton.isHidden = isReachable == true
        onLayoutChange?()
    }

    /// `attempts` leaves time for an application being launched.
    func checkFactoryStudio(attempts: Int = 1) {
        refresh?.cancel()
        guard modeSwitch.state == .on, let client else { return }
        refresh = Task { @MainActor [weak self] in
            for attempt in 1...attempts {
                let isReachable = (try? await client.connect()) != nil
                guard !Task.isCancelled, let self else { return }
                self.isReachable = isReachable
                render()
                if isReachable || attempt == attempts { return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    @objc private func modeChanged() {
        onChange?(modeSwitch.state == .on)
        render()
        checkFactoryStudio()
    }

    @objc private func openFactoryStudio() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CTOFactoryStudioClient.bundleIdentifier) else {
            statusLabel.stringValue = "Introuvable sur ce Mac"
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
        checkFactoryStudio(attempts: 10)
    }
}
