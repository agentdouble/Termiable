import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import AppKit

public final class ArchivedProjectsController: NSViewController {
    public var onRestore: ((WorkspaceProject) -> Void)?
    private let content = ArchiveDocumentView()
    private var projects: [WorkspaceProject] = []
    private var section: NSStackView?
    private var sectionTop: NSLayoutConstraint?
    private var headerInset: CGFloat = 0

    public init() {
        super.init(nibName: nil, bundle: nil)
    }

    public required init?(coder: NSCoder) { nil }

    public override func loadView() {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = content
        content.translatesAutoresizingMaskIntoConstraints = false
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            content.topAnchor.constraint(equalTo: clip.topAnchor),
            content.widthAnchor.constraint(equalTo: clip.widthAnchor),
        ])
        view = scroll
    }

    public func update(_ document: WorkspaceDocument) {
        _ = view
        section?.removeFromSuperview()
        projects = document.projects.compactMap { project in project.archivedAt.map { (project, $0) } }
            .sorted { $0.1 > $1.1 }.map(\.0)
        let rows = projects.map { project in
            let space = document.space(withID: project.spaceID)?.name
            let machine = document.connections.first { $0.id == project.connectionID }?.name
            return row(for: project, location: [space, machine, project.path].compactMap { $0 }.joined(separator: " · "))
        }
        let empty = WorkspaceTheme.label("No archived projects", size: 13, color: WorkspaceTheme.muted)
        let section = SettingsLayout.section("Archived Projects", rows: rows.isEmpty ? [SettingsLayout.wide(empty)] : rows)
        section.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(section)
        self.section = section
        let width = section.widthAnchor.constraint(equalToConstant: SettingsLayout.maximumWidth)
        width.priority = NSLayoutConstraint.Priority(450)
        let top = section.topAnchor.constraint(equalTo: content.topAnchor, constant: headerInset > 0 ? 44 : 18)
        sectionTop = top
        NSLayoutConstraint.activate([
            width,
            section.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            section.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 18),
            section.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -18),
            top,
            section.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
        ])
    }

    public func setHeaderInset(_ inset: CGFloat) {
        headerInset = max(0, inset.rounded())
        sectionTop?.constant = headerInset > 0 ? 44 : 18
    }

    private func row(for project: WorkspaceProject, location: String) -> NSView {
        let title = WorkspaceTheme.label(project.name, size: 13, weight: .medium)
        let path = WorkspaceTheme.label(location, size: 11, color: WorkspaceTheme.muted)
        path.toolTip = location
        for label in [title, path] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let labels = NSStackView(views: [title, path])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        let restore = WorkspaceButton("Restore")
        restore.setAccessibilityLabel("Restore \(project.name)")
        restore.target = self
        restore.action = #selector(restoreProject(_:))
        restore.identifier = NSUserInterfaceItemIdentifier(project.id.uuidString)
        let row = NSView()
        for child in [labels, restore] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
        }
        NSLayoutConstraint.activate([
            labels.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            labels.topAnchor.constraint(equalTo: row.topAnchor),
            labels.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: restore.leadingAnchor, constant: -12),
            restore.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            restore.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualTo: restore.heightAnchor),
        ])
        return SettingsLayout.wide(row)
    }

    @objc private func restoreProject(_ sender: NSButton) {
        if let project = projects.first(where: { $0.id.uuidString == sender.identifier?.rawValue }) { onRestore?(project) }
    }
}

private final class ArchiveDocumentView: NSView {
    override var isFlipped: Bool { true }
}
