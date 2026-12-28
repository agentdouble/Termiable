import AppKit
import ApplicationServices
import AppUI

/// Screen section of the CTO settings. Permissions only show up when something is missing.
final class CTOScreenAccessController: NSViewController {
    var onSelectMode: ((CTOScreenAccessMode) -> Void)?
    var onLayoutChange: (() -> Void)?

    private static let modes: [CTOScreenAccessMode] = [.off, .viewOnly, .control]

    private var mode: CTOScreenAccessMode
    private var status: CTOPeekabooStatus

    let modeControl = NSSegmentedControl(labels: ["Désactivé", "Voir", "Contrôler"], trackingMode: .selectOne, target: nil, action: nil)
    private let installLabel = WorkspaceTheme.label("brew install openclaw/tap/peekaboo", size: 11, color: WorkspaceTheme.attention)
    private let screenButton = WorkspaceButton("Autoriser…")
    private let accessibilityButton = WorkspaceButton("Autoriser…")
    lazy var installRow = CTOSettingsRow.make("Peekaboo absent", installLabel)
    lazy var screenRow = CTOSettingsRow.make("Enregistrement d’écran", screenButton)
    lazy var accessibilityRow = CTOSettingsRow.make("Accessibilité", accessibilityButton)

    init(mode: CTOScreenAccessMode, status: CTOPeekabooStatus) {
        self.mode = mode
        self.status = status
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.segmentStyle = .rounded
        modeControl.setAccessibilityLabel("Accès à l’écran")
        modeControl.setAccessibilityIdentifier("chatable.cto.screenAccess")
        installLabel.isSelectable = true
        installLabel.lineBreakMode = .byTruncatingMiddle
        screenButton.target = self
        screenButton.action = #selector(openScreenRecordingSettings)
        screenButton.toolTip = "Autoriser Termiable dans Réglages Système → Enregistrement de l’écran, puis relancer Termiable"
        accessibilityButton.target = self
        accessibilityButton.action = #selector(openAccessibilitySettings)
        accessibilityButton.toolTip = "Autoriser Termiable dans Réglages Système → Accessibilité"

        let stack = NSStackView(views: [CTOSettingsRow.title("Écran"), modeControl, installRow, screenRow, accessibilityRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = CTOSettingsRow.spacing
        stack.detachesHiddenViews = true
        for row in stack.arrangedSubviews.dropFirst() {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        view = stack
        render()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Permissions change in System Settings, outside the app.
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshStatus), name: NSApplication.didBecomeActiveNotification, object: nil
        )
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    private func render() {
        modeControl.selectedSegment = Self.modes.firstIndex(of: mode) ?? 0
        installRow.isHidden = mode == .off || status.isInstalled
        screenRow.isHidden = mode == .off || status.screenRecordingGranted
        accessibilityRow.isHidden = mode == .off || status.accessibilityGranted
        onLayoutChange?()
    }

    @objc private func modeChanged() {
        mode = Self.modes[max(0, modeControl.selectedSegment)]
        status = CTOPeekabooStatus.inspect()
        if mode != .off && !status.screenRecordingGranted {
            CGRequestScreenCaptureAccess()
        }
        onSelectMode?(mode)
        render()
    }

    @objc private func refreshStatus() {
        status = CTOPeekabooStatus.inspect()
        render()
    }

    @objc private func openScreenRecordingSettings() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAccessibilitySettings() {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
