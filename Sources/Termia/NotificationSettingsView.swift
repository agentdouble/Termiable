import AppKit
import AppUI

/// Settings page for CTO macOS notifications: global toggle, system authorization state, and granular filters.
final class NotificationSettingsView: NSStackView {
    private let settings: TermiaSettings
    private let notifications: CTONotificationManager
    var openSystemNotificationSettings: () -> Void = {
        let urls = [
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.notifications",
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    let globalToggle = NSSwitch()
    let openSettingsButton = WorkspaceButton("Ouvrir Réglages…")
    private(set) var deniedRow: NSView!
    private var deniedDivider: NSView!
    private(set) var authorizationStatus: CTONotificationAuthorizationStatus = .notDetermined

    let detailToggles: [(title: String, key: WritableKeyPath<CTONotificationPreferences, Bool>, control: NSSwitch)] = [
        ("Nouveau message CTO", \.notifyOnCTOMessage, NSSwitch()),
        ("Fin d’un agent", \.notifyOnWorkerSuccess, NSSwitch()),
        ("Erreur d’un agent", \.notifyOnWorkerError, NSSwitch()),
        ("Son de notification", \.playSound, NSSwitch()),
        ("Uniquement quand Termiable est en arrière-plan", \.onlyWhenInBackground, NSSwitch()),
    ]

    private var eventSection: NSStackView!
    private var behaviorSection: NSStackView!
    private var activationObserver: NSObjectProtocol?

    init(settings: TermiaSettings, notifications: CTONotificationManager) {
        self.settings = settings
        self.notifications = notifications
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 26

        globalToggle.target = self
        globalToggle.action = #selector(toggleGlobal)
        globalToggle.setAccessibilityLabel("Notifications CTO")

        openSettingsButton.target = self
        openSettingsButton.action = #selector(openSystemSettings)
        openSettingsButton.setAccessibilityLabel("Ouvrir les réglages système de notifications")

        let primarySection = makePrimarySection()
        addSection(primarySection)

        for (index, item) in detailToggles.enumerated() {
            item.control.tag = index
            item.control.target = self
            item.control.action = #selector(toggleDetail(_:))
            item.control.setAccessibilityLabel(item.title)
        }

        let eventRows = detailToggles.prefix(3).map { SettingsLayout.row($0.title, $0.control) }
        eventSection = SettingsLayout.section("Événements", rows: eventRows)
        addSection(eventSection)

        let behaviorRows = detailToggles.suffix(2).map { SettingsLayout.row($0.title, $0.control) }
        behaviorSection = SettingsLayout.section("Comportement", rows: behaviorRows)
        addSection(behaviorSection)

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshAuthorizationStatus()
        }

        refresh()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
    }

    func refresh() {
        applyPreferences()
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus(completion: (() -> Void)? = nil) {
        notifications.authorizationStatus { [weak self] status in
            DispatchQueue.main.async {
                self?.applyAuthorizationStatus(status)
                completion?()
            }
        }
    }

    func applyAuthorizationStatus(_ status: CTONotificationAuthorizationStatus) {
        authorizationStatus = status
        let showDenied = status == .denied
        deniedDivider.isHidden = !showDenied
        deniedRow.isHidden = !showDenied
    }

    private func makePrimarySection() -> NSStackView {
        let globalRow = SettingsLayout.row("Notifications CTO", globalToggle)

        let deniedLabel = WorkspaceTheme.label("Autorisation refusée dans Réglages Système", size: 13, color: WorkspaceTheme.attention)
        deniedLabel.lineBreakMode = .byTruncatingTail
        deniedLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSView()
        for child in [deniedLabel, openSettingsButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: SettingsLayout.rowHeight),
            deniedLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: SettingsLayout.inset),
            deniedLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            deniedLabel.trailingAnchor.constraint(lessThanOrEqualTo: openSettingsButton.leadingAnchor, constant: -12),
            openSettingsButton.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -SettingsLayout.inset + 4),
            openSettingsButton.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        deniedRow = row

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        deniedDivider = divider

        let card = NSStackView()
        card.orientation = .vertical
        card.spacing = 0
        card.alignment = .leading
        card.detachesHiddenViews = true
        WorkspaceTheme.fill(card, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(card, color: WorkspaceTheme.border)
        card.layer?.borderWidth = 1
        card.layer?.cornerRadius = 8

        card.addArrangedSubview(globalRow)
        card.addArrangedSubview(divider)
        card.addArrangedSubview(row)
        NSLayoutConstraint.activate([
            globalRow.widthAnchor.constraint(equalTo: card.widthAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            divider.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: SettingsLayout.inset),
            divider.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            row.widthAnchor.constraint(equalTo: card.widthAnchor),
        ])

        divider.isHidden = true
        row.isHidden = true

        let section = NSStackView(views: [card])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 8
        card.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        return section
    }

    private func addSection(_ section: NSView) {
        addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    private func applyPreferences() {
        let preferences = settings.ctoNotificationPreferences
        globalToggle.state = preferences.isEnabled ? .on : .off
        for item in detailToggles {
            item.control.state = preferences[keyPath: item.key] ? .on : .off
            item.control.isEnabled = preferences.isEnabled
        }
        let sectionAlpha: CGFloat = preferences.isEnabled ? 1.0 : 0.55
        eventSection.alphaValue = sectionAlpha
        behaviorSection.alphaValue = sectionAlpha
    }

    @objc private func toggleGlobal() {
        let enabled = globalToggle.state == .on
        var preferences = settings.ctoNotificationPreferences
        preferences.isEnabled = enabled
        settings.ctoNotificationPreferences = preferences
        applyPreferences()

        guard enabled else { return }
        notifications.authorizationStatus { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                switch status {
                case .notDetermined:
                    self.notifications.requestAuthorization { [weak self] _, _ in
                        DispatchQueue.main.async {
                            self?.refreshAuthorizationStatus()
                        }
                    }
                case .authorized, .denied, .unavailable:
                    self.applyAuthorizationStatus(status)
                }
            }
        }
    }

    @objc private func toggleDetail(_ sender: NSSwitch) {
        guard detailToggles.indices.contains(sender.tag) else { return }
        var preferences = settings.ctoNotificationPreferences
        preferences[keyPath: detailToggles[sender.tag].key] = sender.state == .on
        settings.ctoNotificationPreferences = preferences
        applyPreferences()
    }

    @objc private func openSystemSettings() {
        openSystemNotificationSettings()
    }
}
