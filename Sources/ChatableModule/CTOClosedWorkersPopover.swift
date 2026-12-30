import AppKit
import AppUI
import RemoteSSH

/// Finished workers, most recent first: read again, put back to work, or forget.
final class CTOClosedWorkersController: NSViewController {
    var onSelect: ((CTOWorkerRecord) -> Void)?
    var onRelaunch: ((UUID) -> Void)?
    var onRemove: ((UUID) -> Void)?
    var onRemoveAll: (() -> Void)?
    var machineColor: ((CTOWorkerRecord) -> NSColor)?

    private static let width: CGFloat = 400
    private static let maxListHeight: CGFloat = 340

    private(set) var rows: [CTOClosedWorkerRow] = []
    let clearButton = WorkspaceButton("Tout effacer")
    private var workers: [CTOWorkerRecord]
    private var isConfirmingClear = false
    private let list = NSStackView()
    private let scrollView = NSScrollView()
    private var listHeight: NSLayoutConstraint?

    init(workers: [CTOWorkerRecord]) {
        self.workers = workers.closedByDate
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        view = root

        clearButton.outlined = false
        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        clearButton.setAccessibilityIdentifier("chatable.cto.closedWorkers.clear")
        let header = CTOSettingsRow.line([CTOSettingsRow.title("Agents terminés"), NSView(), clearButton])
        header.translatesAutoresizingMaskIntoConstraints = false

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.translatesAutoresizingMaskIntoConstraints = false
        let document = ChatFlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = document
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(header)
        root.addSubview(scrollView)
        let listHeight = scrollView.heightAnchor.constraint(equalToConstant: 0)
        self.listHeight = listHeight
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Self.width),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            listHeight,
            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        render()
    }

    func update(workers: [CTOWorkerRecord]) {
        let closed = workers.closedByDate
        guard closed != self.workers else { return }
        self.workers = closed
        if isViewLoaded { render() }
    }

    private func render() {
        // One worker comes or goes at a time: the other rows stay.
        var known = Dictionary(rows.map { ($0.worker.id, $0) }, uniquingKeysWith: { first, _ in first })
        rows = workers.enumerated().map { index, worker in
            let color = machineColor?(worker) ?? WorkspaceMachineAccent.color(
                forConnectionID: worker.connectionID,
                name: worker.connectionName,
                in: []
            )
            if let row = known[worker.id], row.worker == worker, row.machineAccentColor == color {
                known[worker.id] = nil
                row.refreshAge()
                return row
            }
            let row = CTOClosedWorkerRow(worker: worker, machineColor: color)
            row.onPress = { [weak self] in self?.onSelect?(worker) }
            row.onRelaunch = { [weak self] in self?.onRelaunch?(worker.id) }
            row.onRemove = { [weak self] in self?.onRemove?(worker.id) }
            list.insertArrangedSubview(row, at: min(index, list.arrangedSubviews.count))
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            return row
        }
        known.values.forEach { $0.removeFromSuperview() }
        setConfirmingClear(false)
        let height = CGFloat(rows.count) * CTOClosedWorkerRow.height + CGFloat(max(0, rows.count - 1)) * list.spacing
        listHeight?.constant = min(Self.maxListHeight, height)
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    private func setConfirmingClear(_ confirming: Bool) {
        isConfirmingClear = confirming
        clearButton.title = confirming ? "Confirmer l’effacement" : "Tout effacer"
    }

    @objc private func clearTapped() {
        if isConfirmingClear { onRemoveAll?() } else { setConfirmingClear(true) }
    }
}

final class CTOClosedWorkerRow: CTOWorkerSurface {
    var onRelaunch: (() -> Void)?
    var onRemove: (() -> Void)?

    static let height: CGFloat = 44

    let worker: CTOWorkerRecord
    let machineAccentColor: NSColor
    private let dateLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let machineAccentBar = NSView()
    let relaunchButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Relancer", symbolSize: 11)
    let removeButton = WorkspaceButton(symbol: "trash", help: "Supprimer définitivement", symbolSize: 11)

    init(worker: CTOWorkerRecord, machineColor: NSColor? = nil) {
        self.worker = worker
        self.machineAccentColor = machineColor ?? WorkspaceMachineAccent.color(
            forConnectionID: worker.connectionID,
            name: worker.connectionName,
            in: []
        )
        super.init(cornerRadius: 7)
        machineAccentBar.translatesAutoresizingMaskIntoConstraints = false
        machineAccentBar.wantsLayer = true
        machineAccentBar.layer?.cornerRadius = 1.25
        addSubview(machineAccentBar)

        let symbol: String
        switch worker.status {
        case .error: symbol = "exclamationmark.circle"
        case .cancelled: symbol = "stop.circle"
        case .done, .running: symbol = "checkmark.circle"
        }
        let icon = NSImageView()
        icon.image = WorkspaceTheme.symbol(symbol, size: 13, color: worker.statusColor)
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let name = WorkspaceTheme.label(worker.name, size: 12, weight: .medium)
        // The model comes first: only the summary is cut when space runs out.
        let detail = WorkspaceTheme.label("\(worker.modelDisplay) · \(worker.headline)", size: 11, color: WorkspaceTheme.muted)
        for label in [name, detail] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        refreshAge()
        dateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        relaunchButton.target = self
        relaunchButton.action = #selector(relaunchTapped)
        removeButton.target = self
        removeButton.action = #selector(removeTapped)

        let text = NSStackView(views: [name, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let row = NSStackView(views: [icon, text, NSView(), dateLabel, relaunchButton, removeButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 2
        row.setCustomSpacing(9, after: icon)
        row.setCustomSpacing(8, after: text)
        row.setCustomSpacing(6, after: dateLabel)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            machineAccentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            machineAccentBar.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            machineAccentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            machineAccentBar.widthAnchor.constraint(equalToConstant: 2.5),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = worker.metaParts.joined(separator: " · ")
        setAccessibilityLabel("\(worker.name), \(worker.statusTitle), \(worker.modelDisplay)")
        setAccessibilityChildren([relaunchButton, removeButton])
        hoverChanged()
    }

    required init?(coder: NSCoder) { nil }

    private static let ageFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.unitsStyle = .abbreviated
        formatter.dateTimeStyle = .named
        return formatter
    }()

    func refreshAge() {
        let closedAt = worker.closedAt ?? worker.updatedAt
        dateLabel.stringValue = closedAt.timeIntervalSinceNow > -60
            ? "à l’instant" : Self.ageFormatter.localizedString(for: closedAt, relativeTo: Date())
    }

    override func hoverChanged() {
        WorkspaceTheme.fill(
            self,
            color: WorkspaceMachineAccent.tintedSurface(
                base: WorkspaceTheme.canvas,
                accent: machineAccentColor,
                nightFraction: isHovered ? 0.13 : 0.04,
                dayFraction: isHovered ? 0.10 : 0.03
            )
        )
        WorkspaceTheme.fill(
            machineAccentBar,
            color: WorkspaceMachineAccent.tintedBorder(
                accent: machineAccentColor,
                nightAlpha: isHovered ? 1.0 : 0.78,
                dayAlpha: isHovered ? 1.0 : 0.82
            )
        )
    }

    @objc private func relaunchTapped() { onRelaunch?() }
    @objc private func removeTapped() { onRemove?() }
}
