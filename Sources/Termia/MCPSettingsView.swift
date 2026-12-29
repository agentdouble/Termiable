import AppKit
import AppUI
import AgentsCore
import ChatableModule

/// Read-only settings page showing MCP servers attached to CTO and Workers.
final class MCPSettingsView: NSStackView {
    /// Reads the active CTO and Workers runtime selection from the workspace.
    var readContext: () -> MCPInspectionContext = { MCPInspectionContext() }
    /// Runs the MCP inspection; overridable in tests and visual previews.
    var inspect: (MCPInspectionContext) -> MCPInspectionSnapshot = { context in
        MCPServerInspector.inspect(context: context)
    }

    let refreshButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Actualiser les serveurs MCP", title: "Actualiser")
    private(set) var snapshot: MCPInspectionSnapshot?

    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .vertical
        alignment = .leading
        spacing = 24
        refreshButton.target = self
        refreshButton.action = #selector(refreshAction)
        refreshButton.setAccessibilityIdentifier("settings.mcp.refresh")
        refreshButton.setAccessibilityLabel("Actualiser les serveurs MCP")
    }

    required init?(coder: NSCoder) { nil }

    func refresh() {
        let context = readContext()
        let next = inspect(context)
        apply(next)
    }

    func apply(_ snapshot: MCPInspectionSnapshot) {
        self.snapshot = snapshot
        for view in arrangedSubviews {
            removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let ctoHeader = makeHeaderRow(
            title: "CTO · \(snapshot.context.ctoRuntime.title)",
            trailing: refreshButton
        )
        let ctoRows: [NSView] = snapshot.ctoServers.isEmpty
            ? [makeEmptyRow("Aucun serveur MCP pour \(snapshot.context.ctoRuntime.title)")]
            : snapshot.ctoServers.map { makeServerRow($0, showRuntime: false) }
        addSection(header: ctoHeader, rows: ctoRows)

        let workersTitle = "Workers · \(snapshot.context.workersMode.summary)"
        let showRuntimeInWorkers = snapshot.context.workerRuntimes.count > 1
        let workerRows: [NSView] = snapshot.workerServers.isEmpty
            ? [makeEmptyRow("Aucun serveur MCP pour les Workers")]
            : snapshot.workerServers.map { makeServerRow($0, showRuntime: showRuntimeInWorkers) }
        addSection(header: makeHeaderRow(title: workersTitle, trailing: nil), rows: workerRows)
    }

    @objc private func refreshAction() {
        refresh()
    }

    private func addSection(header: NSView, rows: [NSView]) {
        let card = SettingsLayout.section(rows: rows)
        let container = NSStackView(views: [header, card])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 8
        header.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        card.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        addArrangedSubview(container)
        container.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    private func makeHeaderRow(title: String, trailing: NSView?) -> NSView {
        let row = NSView()
        let label = WorkspaceTheme.label(title, size: 13, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)

        if let trailing {
            trailing.removeFromSuperview()
            trailing.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(trailing)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -12),
                trailing.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                trailing.topAnchor.constraint(equalTo: row.topAnchor),
                trailing.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                label.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                label.topAnchor.constraint(equalTo: row.topAnchor),
                label.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            ])
        }
        return row
    }

    private func makeEmptyRow(_ message: String) -> NSView {
        let label = WorkspaceTheme.label(message, size: 13, color: WorkspaceTheme.muted)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return SettingsLayout.wide(label, verticalInset: 14)
    }

    private func makeServerRow(_ entry: MCPServerEntry, showRuntime: Bool) -> NSView {
        let nameLabel = WorkspaceTheme.label(entry.name, size: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var titleViews: [NSView] = [nameLabel]
        if showRuntime {
            titleViews.append(makeBadge(entry.runtime.title))
        }
        titleViews.append(makeBadge(entry.transport.label))

        let titleRow = NSStackView(views: titleViews)
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6

        let detailText = "\(entry.targetSummary) · \(entry.sourcePath)"
        let detailLabel = WorkspaceTheme.label(detailText, size: 11.5, color: WorkspaceTheme.muted)
        detailLabel.font = WorkspaceTheme.mono(11.5)
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let leftStack = NSStackView(views: [titleRow, detailLabel])
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 3
        leftStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let status = makeStatusView(isEnabled: entry.isEnabled)
        status.setContentHuggingPriority(.required, for: .horizontal)
        status.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSView()
        row.toolTip = "\(entry.name) (\(entry.runtime.title)) — \(entry.sourcePath)"
        row.alphaValue = entry.isEnabled ? 1.0 : 0.65
        for child in [leftStack, status] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
        }
        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: SettingsLayout.inset),
            leftStack.topAnchor.constraint(equalTo: row.topAnchor, constant: 10),
            leftStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -10),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: status.leadingAnchor, constant: -14),
            status.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -SettingsLayout.inset),
            status.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func makeBadge(_ text: String) -> NSView {
        let label = WorkspaceTheme.label(text, size: 10.5, color: WorkspaceTheme.muted, weight: .medium)
        label.font = WorkspaceTheme.mono(10.5, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false

        let pill = NSView()
        WorkspaceTheme.fill(pill, color: WorkspaceTheme.messageFill)
        WorkspaceTheme.setBorder(pill, color: WorkspaceTheme.border)
        pill.layer?.borderWidth = 1
        pill.layer?.cornerRadius = 4
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -1.5),
        ])
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.required, for: .horizontal)
        return pill
    }

    private func makeStatusView(isEnabled: Bool) -> NSView {
        let dot = NSView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(dot, color: isEnabled ? WorkspaceTheme.accent : WorkspaceTheme.muted)
        dot.layer?.cornerRadius = 3.5
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
        ])

        let label = WorkspaceTheme.label(
            isEnabled ? "Actif" : "Désactivé",
            size: 12,
            color: isEnabled ? WorkspaceTheme.text : WorkspaceTheme.muted,
            weight: isEnabled ? .medium : .regular
        )
        let stack = NSStackView(views: [dot, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return stack
    }
}
