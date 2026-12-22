import AppKit

/// Display choices for the sidebar, next to a drawing that follows them.
final class SidebarSettingsView: NSView {
    private let settings: TermiaSettings
    private let density = SegmentedPill([("Compact", nil), ("Confortable", nil)], label: "Espacement des lignes")
    private let preview = SidebarPreviewView()
    private let toggles: [(title: String, key: WritableKeyPath<SidebarPreferences, Bool>, control: NSSwitch)] = [
        ("Afficher les agents en cours", \.showsAgents, NSSwitch()),
        ("Afficher les quotas des agents", \.showsUsage, NSSwitch()),
        ("Compter les sessions des projets repliés", \.countsCollapsedSessions, NSSwitch()),
    ]
    private var wide: [NSLayoutConstraint] = []
    private var narrow: [NSLayoutConstraint] = []

    init(settings: TermiaSettings) {
        self.settings = settings
        super.init(frame: .zero)
        density.onChange = { [weak self] index in
            self?.settings.sidebarPreferences.isCompact = index == 0
            self?.refresh()
        }
        var rows = [SettingsLayout.row("Espacement des lignes", density)]
        for (index, toggle) in toggles.enumerated() {
            toggle.control.tag = index
            toggle.control.target = self
            toggle.control.action = #selector(flip(_:))
            toggle.control.setAccessibilityLabel(toggle.title)
            rows.append(SettingsLayout.row(toggle.title, toggle.control))
        }
        let section = SettingsLayout.section(rows: rows)
        for child in [section, preview] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        // Yields while the window narrows, until the drawing moves under the card.
        let sideBySide = preview.trailingAnchor.constraint(equalTo: trailingAnchor)
        sideBySide.priority = NSLayoutConstraint.Priority(440)
        wide = [
            section.trailingAnchor.constraint(equalTo: preview.leadingAnchor, constant: -20),
            preview.topAnchor.constraint(equalTo: topAnchor),
            sideBySide,
        ]
        narrow = [
            section.trailingAnchor.constraint(equalTo: trailingAnchor),
            preview.topAnchor.constraint(equalTo: section.bottomAnchor, constant: 20),
            preview.leadingAnchor.constraint(equalTo: leadingAnchor),
        ]
        NSLayoutConstraint.activate([
            section.topAnchor.constraint(equalTo: topAnchor),
            section.leadingAnchor.constraint(equalTo: leadingAnchor),
            section.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            preview.widthAnchor.constraint(equalToConstant: 216),
            preview.heightAnchor.constraint(equalToConstant: 344),
            preview.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ] + narrow)
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let fits = newSize.width >= 600
        guard fits != wide[0].isActive else { return }
        NSLayoutConstraint.deactivate(fits ? narrow : wide)
        NSLayoutConstraint.activate(fits ? wide : narrow)
    }

    func refresh() {
        let preferences = settings.sidebarPreferences
        density.selectedIndex = preferences.isCompact ? 0 : 1
        for toggle in toggles { toggle.control.state = preferences[keyPath: toggle.key] ? .on : .off }
        preview.preferences = preferences
    }

    @objc private func flip(_ sender: NSSwitch) {
        settings.sidebarPreferences[keyPath: toggles[sender.tag].key] = sender.state == .on
        refresh()
    }
}

/// A still sidebar with made-up projects.
private final class SidebarPreviewView: NSView {
    var preferences = SidebarPreferences() { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 8
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Aperçu de la barre latérale")
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let rail: CGFloat = 40
        WorkspaceTheme.border.setFill()
        NSRect(x: rail, y: 0, width: 1, height: bounds.height).fill()
        if preferences.showsUsage {
            for (index, used) in [0.2, 0.55, 0.4].enumerated() {
                let track = NSRect(x: 9, y: bounds.height - 58 + CGFloat(index) * 18, width: 22, height: 4)
                WorkspaceTheme.text.withAlphaComponent(0.18).setFill()
                NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
                WorkspaceTheme.text.setFill()
                NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: track.width * used, height: 4),
                             xRadius: 2, yRadius: 2).fill()
            }
        }
        let height = preferences.rowHeight
        let count = { (value: String) in self.preferences.countsCollapsedSessions ? value : "" }
        let rows: [(title: String, isProject: Bool, trailing: String)] = [
            ("termia", true, ""), ("Ambiance nocturne", false, ""), ("Revue du moteur VT", false, "•"),
            ("brefgo", true, count("3")), ("notes", true, count("1")),
        ]
        for (index, row) in rows.enumerated() {
            draw(row.title, y: 10 + CGFloat(index) * height, height: height, isProject: row.isProject, trailing: row.trailing)
        }
        guard preferences.showsAgents else { return }
        let top = bounds.height - 20 - 3 * height
        WorkspaceTheme.border.setFill()
        NSRect(x: rail, y: top, width: bounds.width - rail, height: 1).fill()
        draw("Agents", y: top + 10, height: height, isProject: true, trailing: "")
        draw("Revue du moteur VT", y: top + 10 + height, height: height, isProject: false, trailing: "•")
        draw("Ambiance nocturne", y: top + 10 + 2 * height, height: height, isProject: false, trailing: "")
    }

    private func draw(_ title: String, y: CGFloat, height: CGFloat, isProject: Bool, trailing: String) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.ui(11.5, weight: isProject ? .semibold : .regular),
            .foregroundColor: WorkspaceTheme.text, .paragraphStyle: paragraph,
        ]
        let line = y + (height - 15) / 2
        (title as NSString).draw(in: NSRect(x: 52, y: line, width: bounds.width - 52 - 28, height: 15), withAttributes: attributes)
        if trailing == "•" {
            WorkspaceTheme.attention.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.width - 19, y: y + height / 2 - 3.5, width: 7, height: 7)).fill()
        } else if !trailing.isEmpty {
            (trailing as NSString).draw(at: NSPoint(x: bounds.width - 19, y: line), withAttributes: [
                .font: WorkspaceTheme.ui(11), .foregroundColor: WorkspaceTheme.muted,
            ])
        }
    }
}
