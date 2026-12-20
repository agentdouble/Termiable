import AppKit
import AppUI
import AgentBrowserCore
import ChromiumBrowser

public protocol AgentBrowserSettingsControlling: AnyObject {
    var agentBrowserEnabled: Bool { get }
    func setAgentBrowserEnabled(_ enabled: Bool) throws
}

public final class AgentBrowserSettingsView: NSStackView {
    private let settings: AgentBrowserSettingsControlling
    private let toggle = NSSwitch()
    private let status = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let install = WorkspaceButton("Get Chrome")

    public init(settings: AgentBrowserSettingsControlling) {
        self.settings = settings
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 14
        toggle.target = self; toggle.action = #selector(change)
        toggle.setAccessibilityLabel("Agent Browser")
        install.target = self; install.action = #selector(getChrome)
        status.maximumNumberOfLines = 3; status.lineBreakMode = .byWordWrapping
        let section = SettingsLayout.section("Chrome", rows: [SettingsLayout.row("Agent Browser", toggle)], footer: status)
        addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        addArrangedSubview(install)
        refresh()
    }

    public required init?(coder: NSCoder) { nil }

    public func refresh() {
        toggle.state = settings.agentBrowserEnabled ? .on : .off
        install.isHidden = ChromiumEngine.available || BrowserController.chromeInstalled
        status.textColor = WorkspaceTheme.muted
        status.stringValue = ChromiumEngine.available
            ? (settings.agentBrowserEnabled ? "Codex, Claude, AGY and Pi use the Chrome tabs attached to their session." : "")
            : BrowserController.chromeInstalled
            ? (settings.agentBrowserEnabled ? "New local Codex, Claude, AGY and Pi sessions use the shared agent window." : "")
            : "Google Chrome is required."
    }

    @objc private func change() {
        do { try settings.setAgentBrowserEnabled(toggle.state == .on); refresh() }
        catch { toggle.state = settings.agentBrowserEnabled ? .on : .off; status.textColor = WorkspaceTheme.attention; status.stringValue = error.localizedDescription }
    }

    @objc private func getChrome() { NSWorkspace.shared.open(URL(string: "https://www.google.com/chrome/")!) }
}
