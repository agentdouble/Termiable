import AgentsCore
import AppKit
import AppUI

// MARK: - CTO Workers Strip (below topBar in CTO mode)

final class CTOWorkersStripView: NSView {
    var onSelectWorker: ((CTOWorkerRecord, NSView) -> Void)?

    private let scrollView = NSScrollView()
    private let chipsStack = NSStackView()
    private let bottomDivider = NSView()
    private var workers: [CTOWorkerRecord] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)

        chipsStack.orientation = .horizontal
        chipsStack.alignment = .centerY
        chipsStack.spacing = 6
        chipsStack.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        chipsStack.translatesAutoresizingMaskIntoConstraints = false

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = chipsStack
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        WorkspaceTheme.fill(bottomDivider, color: WorkspaceTheme.border)
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false

        addSubview(scrollView)
        addSubview(bottomDivider)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),

            chipsStack.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            chipsStack.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            chipsStack.heightAnchor.constraint(equalTo: scrollView.contentView.heightAnchor),

            bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(workers: [CTOWorkerRecord]) {
        self.workers = workers
        isHidden = workers.isEmpty
        for view in chipsStack.arrangedSubviews {
            chipsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for worker in workers {
            let chip = CTOWorkerChipView(worker: worker)
            chip.onClick = { [weak self, weak chip] in
                guard let self, let chip else { return }
                self.onSelectWorker?(worker, chip)
            }
            chipsStack.addArrangedSubview(chip)
        }
    }

    func refreshThemeColors() {
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        WorkspaceTheme.fill(bottomDivider, color: WorkspaceTheme.border)
        update(workers: workers)
    }
}

private final class CTOWorkerChipView: NSView {
    var onClick: (() -> Void)?

    private let worker: CTOWorkerRecord
    private var isHovered = false { didSet { updateBackground() } }
    private var tracking: NSTrackingArea?

    init(worker: CTOWorkerRecord) {
        self.worker = worker
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        updateBackground()

        let dot = NSView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        WorkspaceTheme.fill(dot, color: Self.dotColor(for: worker.status))

        let title = WorkspaceTheme.label(worker.name, size: 11.5, color: WorkspaceTheme.text, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let subtitleText: String
        if worker.status == .running, let live = worker.liveActivity, !live.isEmpty {
            subtitleText = live
        } else {
            subtitleText = worker.agent.title
        }
        let subtitle = WorkspaceTheme.label(subtitleText, size: 10.5, color: WorkspaceTheme.muted, weight: .regular)
        subtitle.lineBreakMode = .byTruncatingTail

        let row = NSStackView(views: [dot, title, subtitle])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            widthAnchor.constraint(lessThanOrEqualToConstant: 260),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        var tipLines = ["\(worker.name) (\(worker.agent.title))", "Dossier : \(worker.relativePath)"]
        if let branch = worker.worktreeBranch {
            tipLines.append("Worktree : \(branch)")
        }
        if let live = worker.liveActivity, worker.status == .running {
            tipLines.append(live)
        } else if let err = worker.lastError, !err.isEmpty {
            tipLines.append("Erreur : \(err)")
        }
        toolTip = tipLines.joined(separator: "\n")
        setAccessibilityRole(.button)
        setAccessibilityLabel("Worker \(worker.name)")
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }

    private func updateBackground() {
        WorkspaceTheme.fill(self, color: isHovered ? WorkspaceTheme.selected : WorkspaceTheme.sidebar)
    }

    private static func dotColor(for status: CTOWorkerStatus) -> NSColor {
        switch status {
        case .running: return WorkspaceTheme.accent
        case .done: return NSColor.systemGreen
        case .error: return WorkspaceTheme.attention
        case .cancelled: return WorkspaceTheme.muted
        }
    }
}

// MARK: - CTO Worker Inspector Popover

final class CTOWorkerInspectorController: NSViewController {
    var onStop: ((UUID) -> Void)?
    var onOpenInChatable: ((CTOWorkerRecord) -> Void)?
    var onOpenInTerminal: ((CTOWorkerRecord) -> Void)?
    var onRemove: ((UUID) -> Void)?

    private(set) var worker: CTOWorkerRecord

    private let dotView = NSView()
    private let titleLabel = WorkspaceTheme.label("", size: 13.5, color: WorkspaceTheme.text, weight: .semibold)
    private let metaLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .regular)
    private let stopButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter l’agent", symbolSize: 10.5)
    private let openChatableButton = WorkspaceButton(symbol: "bubble.left.and.bubble.right", help: "Ouvrir dans un onglet Chatable", symbolSize: 12)
    private let openTerminalButton = WorkspaceButton(symbol: "terminal", help: "Reprendre dans un terminal", symbolSize: 12)
    private let removeButton = WorkspaceButton(symbol: "trash", help: "Supprimer de la liste", symbolSize: 11.5)
    private let scrollView = NSScrollView()
    private let documentView = ChatFlippedDocumentView()
    private let turnsStack = NSStackView()

    init(worker: CTOWorkerRecord) {
        self.worker = worker
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 420))
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        view = root

        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4

        titleLabel.lineBreakMode = .byTruncatingTail
        metaLabel.lineBreakMode = .byTruncatingMiddle

        let titleCol = NSStackView(views: [titleLabel, metaLabel])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 2
        titleCol.translatesAutoresizingMaskIntoConstraints = false

        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        openChatableButton.target = self
        openChatableButton.action = #selector(openChatableTapped)
        openTerminalButton.target = self
        openTerminalButton.action = #selector(openTerminalTapped)
        removeButton.target = self
        removeButton.action = #selector(removeTapped)

        let actions = NSStackView(views: [stopButton, openChatableButton, openTerminalButton, removeButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 4
        actions.detachesHiddenViews = true
        actions.translatesAutoresizingMaskIntoConstraints = false

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(dotView)
        header.addSubview(titleCol)
        header.addSubview(actions)

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.translatesAutoresizingMaskIntoConstraints = false

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        turnsStack.orientation = .vertical
        turnsStack.alignment = .leading
        turnsStack.spacing = 14
        turnsStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(turnsStack)

        root.addSubview(header)
        root.addSubview(divider)
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),

            dotView.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            dotView.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 8),
            dotView.heightAnchor.constraint(equalToConstant: 8),

            titleCol.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
            titleCol.topAnchor.constraint(equalTo: header.topAnchor),
            titleCol.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            titleCol.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -10),

            actions.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            actions.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            divider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            turnsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 14),
            turnsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -14),
            turnsStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 12),
            turnsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -14),
        ])

        render()
    }

    func update(worker: CTOWorkerRecord) {
        self.worker = worker
        guard isViewLoaded else { return }
        render()
    }

    private func render() {
        let dotColor: NSColor
        switch worker.status {
        case .running: dotColor = WorkspaceTheme.accent
        case .done: dotColor = NSColor.systemGreen
        case .error: dotColor = WorkspaceTheme.attention
        case .cancelled: dotColor = WorkspaceTheme.muted
        }
        WorkspaceTheme.fill(dotView, color: dotColor)

        titleLabel.stringValue = worker.name
        var metaParts = [worker.agent.title, worker.relativePath]
        if let branch = worker.worktreeBranch {
            metaParts.append(branch)
        }
        if worker.status == .running, let live = worker.liveActivity, !live.isEmpty {
            metaParts.append(live)
        }
        if let usageText = worker.usage?.compactDisplay(agent: worker.agent, modelHint: worker.model) {
            metaParts.append(usageText)
        }
        metaLabel.stringValue = metaParts.joined(separator: " · ")

        stopButton.isHidden = worker.status != .running
        removeButton.isHidden = worker.status == .running

        for sub in turnsStack.arrangedSubviews {
            turnsStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        for turn in worker.turns {
            let promptLabel = WorkspaceTheme.label(turn.prompt, size: 12, color: WorkspaceTheme.text, weight: .medium)
            promptLabel.maximumNumberOfLines = 0
            promptLabel.lineBreakMode = .byWordWrapping
            promptLabel.isSelectable = true

            let promptBox = NSView()
            promptBox.translatesAutoresizingMaskIntoConstraints = false
            WorkspaceTheme.fill(promptBox, color: WorkspaceTheme.sidebar)
            WorkspaceTheme.setBorder(promptBox, color: WorkspaceTheme.border)
            promptBox.layer?.borderWidth = 1
            promptBox.layer?.cornerRadius = 8
            promptLabel.translatesAutoresizingMaskIntoConstraints = false
            promptBox.addSubview(promptLabel)
            NSLayoutConstraint.activate([
                promptLabel.leadingAnchor.constraint(equalTo: promptBox.leadingAnchor, constant: 10),
                promptLabel.trailingAnchor.constraint(equalTo: promptBox.trailingAnchor, constant: -10),
                promptLabel.topAnchor.constraint(equalTo: promptBox.topAnchor, constant: 7),
                promptLabel.bottomAnchor.constraint(equalTo: promptBox.bottomAnchor, constant: -7),
            ])
            turnsStack.addArrangedSubview(promptBox)
            promptBox.widthAnchor.constraint(equalTo: turnsStack.widthAnchor).isActive = true

            if !turn.activities.isEmpty {
                let traceText = turn.activities.suffix(8).joined(separator: " → ")
                let trace = WorkspaceTheme.label(traceText, size: 10.5, color: WorkspaceTheme.muted, weight: .regular)
                trace.maximumNumberOfLines = 2
                trace.lineBreakMode = .byTruncatingHead
                turnsStack.addArrangedSubview(trace)
                trace.widthAnchor.constraint(equalTo: turnsStack.widthAnchor).isActive = true
            }

            let responseTrimmed = turn.response.trimmingCharacters(in: .whitespacesAndNewlines)
            if !responseTrimmed.isEmpty {
                let md = ChatMarkdownView()
                md.translatesAutoresizingMaskIntoConstraints = false
                md.setMarkdown(responseTrimmed)
                turnsStack.addArrangedSubview(md)
                md.widthAnchor.constraint(equalTo: turnsStack.widthAnchor).isActive = true
            } else if worker.status == .running && turn.id == worker.turns.last?.id {
                let waiting = WorkspaceTheme.label(worker.liveActivity ?? "En cours…", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)
                turnsStack.addArrangedSubview(waiting)
            }

            if let err = turn.error, !err.isEmpty {
                let errLabel = WorkspaceTheme.label(err, size: 11.5, color: WorkspaceTheme.attention, weight: .medium)
                errLabel.maximumNumberOfLines = 0
                errLabel.lineBreakMode = .byWordWrapping
                errLabel.isSelectable = true
                turnsStack.addArrangedSubview(errLabel)
                errLabel.widthAnchor.constraint(equalTo: turnsStack.widthAnchor).isActive = true
            }
        }
    }

    @objc private func stopTapped() { onStop?(worker.id) }
    @objc private func openChatableTapped() { onOpenInChatable?(worker) }
    @objc private func openTerminalTapped() { onOpenInTerminal?(worker) }
    @objc private func removeTapped() { onRemove?(worker.id) }
}
