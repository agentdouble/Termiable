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
    private static let title = "Autoriser les agents à utiliser Chrome"
    private let toggle = NSSwitch()
    private let status = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private let install = WorkspaceButton("Télécharger Chrome")

    public init(settings: AgentBrowserSettingsControlling) {
        self.settings = settings
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 14
        toggle.target = self; toggle.action = #selector(change)
        toggle.setAccessibilityLabel(Self.title)
        install.target = self; install.action = #selector(getChrome)
        status.maximumNumberOfLines = 3; status.lineBreakMode = .byWordWrapping
        let section = SettingsLayout.section(rows: [SettingsLayout.row(Self.title, toggle)], footer: status)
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
        defer { status.isHidden = status.stringValue.isEmpty }
        status.stringValue = ChromiumEngine.available
            ? (settings.agentBrowserEnabled ? "Codex, Claude, AGY et Pi utilisent les onglets Chrome rattachés à leur session." : "")
            : BrowserController.chromeInstalled
            ? (settings.agentBrowserEnabled ? "Les nouvelles sessions locales de Codex, Claude, AGY et Pi utilisent la fenêtre commune des agents." : "")
            : "Google Chrome doit être installé sur ce Mac."
    }

    @objc private func change() {
        do { try settings.setAgentBrowserEnabled(toggle.state == .on); refresh() }
        catch { toggle.state = settings.agentBrowserEnabled ? .on : .off; status.textColor = WorkspaceTheme.attention; status.stringValue = error.localizedDescription; status.isHidden = false }
    }

    @objc private func getChrome() { NSWorkspace.shared.open(URL(string: "https://www.google.com/chrome/")!) }
}
