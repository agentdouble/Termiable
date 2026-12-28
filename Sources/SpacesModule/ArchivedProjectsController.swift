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
    public var onRemove: ((WorkspaceProject) -> Void)?
    private let content = ArchiveDocumentView()
    private var projects: [WorkspaceProject] = []
    private var section: NSStackView?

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
        // Below the title bar band, where macOS would blur the content.
        view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.canvas)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 36),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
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
        let empty = WorkspaceTheme.label("Aucun projet archivé", size: 13, color: WorkspaceTheme.muted)
        let section = SettingsLayout.section(rows: rows.isEmpty ? [SettingsLayout.wide(empty, verticalInset: 16)] : rows)
        section.insertArrangedSubview(SettingsLayout.title("Projets archivés"), at: 0)
        section.spacing = 26
        section.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(section)
        self.section = section
        let width = section.widthAnchor.constraint(equalToConstant: SettingsLayout.maximumWidth)
        width.priority = NSLayoutConstraint.Priority(450)
        NSLayoutConstraint.activate([
            width,
            section.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            section.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
            section.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            section.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            section.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
        ])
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
        let remove = WorkspaceButton("Retirer…")
        remove.setAccessibilityLabel("Retirer \(project.name)")
        remove.target = self
        remove.action = #selector(removeProject(_:))
        remove.identifier = NSUserInterfaceItemIdentifier(project.id.uuidString)
        let restore = WorkspaceButton("Restaurer")
        restore.setAccessibilityLabel("Restaurer \(project.name)")
        restore.target = self
        restore.action = #selector(restoreProject(_:))
        restore.identifier = NSUserInterfaceItemIdentifier(project.id.uuidString)
        let row = NSView()
        for child in [labels, remove, restore] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
        }
        NSLayoutConstraint.activate([
            labels.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            labels.topAnchor.constraint(equalTo: row.topAnchor),
            labels.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: remove.leadingAnchor, constant: -12),
            remove.trailingAnchor.constraint(equalTo: restore.leadingAnchor, constant: -8),
            remove.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            restore.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            restore.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualTo: restore.heightAnchor),
        ])
        return SettingsLayout.wide(row)
    }

    @objc private func restoreProject(_ sender: NSButton) {
        if let project = projects.first(where: { $0.id.uuidString == sender.identifier?.rawValue }) { onRestore?(project) }
    }

    @objc private func removeProject(_ sender: NSButton) {
        if let project = projects.first(where: { $0.id.uuidString == sender.identifier?.rawValue }) { onRemove?(project) }
    }
}

private final class ArchiveDocumentView: NSView {
    override var isFlipped: Bool { true }
}
