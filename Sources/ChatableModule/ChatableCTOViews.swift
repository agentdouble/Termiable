import AgentsCore
import AppKit
import AppUI
import RemoteSSH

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
        var metaParts = [worker.agent.title]
        if let machine = worker.connectionName, !machine.isEmpty {
            metaParts.append(machine)
        }
        metaParts.append(worker.relativePath)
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

// MARK: - Inline Live Agent Card (Rendered directly inside CTO chat transcript)

final class CTOWorkerCardRowView: NSView {
    var onInspect: ((CTOWorkerRecord, NSView) -> Void)?
    var onStop: ((UUID) -> Void)?
    var onOpenInChatable: ((CTOWorkerRecord) -> Void)?
    var onOpenInTerminal: ((CTOWorkerRecord) -> Void)?

    private(set) var worker: CTOWorkerRecord
    private let card = NSView()
    private let dotView = NSView()
    private let titleLabel = WorkspaceTheme.label("", size: 12.5, color: WorkspaceTheme.text, weight: .semibold)
    private let metaLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .regular)
    private let statusBadge = WorkspaceTheme.label("", size: 10.5, color: WorkspaceTheme.muted, weight: .medium)
    private let stopButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter l’agent", symbolSize: 9.5)
    private let openChatableButton = WorkspaceButton(symbol: "bubble.left.and.bubble.right", help: "Ouvrir dans un onglet Chatable", symbolSize: 11)
    private let openTerminalButton = WorkspaceButton(symbol: "terminal", help: "Reprendre dans un terminal", symbolSize: 11)
    private let bodyLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)
    private let previewBox = NSView()
    private let previewLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .regular)
    private var isHovered = false { didSet { updateCardSurface() } }
    private var tracking: NSTrackingArea?

    init(worker: CTOWorkerRecord) {
        self.worker = worker
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        buildLayout()
        update(worker: worker)
    }

    required init?(coder: NSCoder) { nil }

    private func buildLayout() {
        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.borderWidth = 1
        updateCardSurface()
        addSubview(card)

        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4

        titleLabel.lineBreakMode = .byTruncatingTail
        metaLabel.lineBreakMode = .byTruncatingMiddle
        statusBadge.setContentHuggingPriority(.required, for: .horizontal)

        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        openChatableButton.target = self
        openChatableButton.action = #selector(openChatableTapped)
        openTerminalButton.target = self
        openTerminalButton.action = #selector(openTerminalTapped)

        let actions = NSStackView(views: [statusBadge, stopButton, openChatableButton, openTerminalButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 4
        actions.detachesHiddenViews = true
        actions.translatesAutoresizingMaskIntoConstraints = false

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(dotView)
        header.addSubview(titleLabel)
        header.addSubview(metaLabel)
        header.addSubview(actions)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        bodyLabel.maximumNumberOfLines = 2
        bodyLabel.lineBreakMode = .byTruncatingTail

        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.wantsLayer = true
        previewBox.layer?.cornerRadius = 6
        WorkspaceTheme.fill(previewBox, color: WorkspaceTheme.canvas)
        previewLabel.font = WorkspaceTheme.mono(10.5, weight: .regular)
        previewLabel.maximumNumberOfLines = 3
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewBox.addSubview(previewLabel)
        NSLayoutConstraint.activate([
            previewLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 8),
            previewLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -8),
            previewLabel.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 5),
            previewLabel.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -5),
        ])

        let contentStack = NSStackView(views: [header, bodyLabel, previewBox])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 6
        contentStack.detachesHiddenViews = true
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(contentStack)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),

            contentStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            contentStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            contentStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
            contentStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9),

            header.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            bodyLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            previewBox.widthAnchor.constraint(equalTo: contentStack.widthAnchor),

            dotView.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            dotView.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 8),
            dotView.heightAnchor.constraint(equalToConstant: 8),

            titleLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 7),
            titleLabel.topAnchor.constraint(equalTo: header.topAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -8),

            metaLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            metaLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            metaLabel.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -8),

            actions.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            actions.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            stopButton.widthAnchor.constraint(equalToConstant: 24),
            stopButton.heightAnchor.constraint(equalToConstant: 24),
            openChatableButton.widthAnchor.constraint(equalToConstant: 24),
            openChatableButton.heightAnchor.constraint(equalToConstant: 24),
            openTerminalButton.widthAnchor.constraint(equalToConstant: 24),
            openTerminalButton.heightAnchor.constraint(equalToConstant: 24),
        ])

        setAccessibilityRole(.group)
        setAccessibilityIdentifier("chatable.cto.workerCard.\(worker.id.uuidString)")
    }

    func update(worker: CTOWorkerRecord) {
        self.worker = worker

        let dotColor: NSColor
        let statusText: String
        let statusColor: NSColor
        switch worker.status {
        case .running:
            dotColor = WorkspaceTheme.accent
            statusText = "En cours"
            statusColor = WorkspaceTheme.accent
        case .done:
            dotColor = NSColor.systemGreen
            statusText = "Terminé"
            statusColor = WorkspaceTheme.muted
        case .error:
            dotColor = WorkspaceTheme.attention
            statusText = "Erreur"
            statusColor = WorkspaceTheme.attention
        case .cancelled:
            dotColor = WorkspaceTheme.muted
            statusText = "Arrêté"
            statusColor = WorkspaceTheme.muted
        }

        WorkspaceTheme.fill(dotView, color: dotColor)
        titleLabel.stringValue = worker.name
        statusBadge.stringValue = statusText
        statusBadge.textColor = statusColor
        stopButton.isHidden = worker.status != .running

        var metaParts = [worker.agent.title]
        if let machine = worker.connectionName, !machine.isEmpty {
            metaParts.append(machine)
        }
        metaParts.append(worker.relativePath)
        if let branch = worker.worktreeBranch {
            metaParts.append(branch)
        }
        if worker.turns.count > 1 {
            metaParts.append("\(worker.turns.count) tours")
        }
        if let usageText = worker.usage?.compactDisplay(agent: worker.agent, modelHint: worker.model) {
            metaParts.append(usageText)
        }
        metaLabel.stringValue = metaParts.joined(separator: " · ")

        switch worker.status {
        case .running:
            bodyLabel.textColor = WorkspaceTheme.muted
            bodyLabel.stringValue = worker.liveActivity ?? "Travail en cours…"
            bodyLabel.isHidden = false
            if let liveOut = worker.liveOutputPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !liveOut.isEmpty {
                previewLabel.stringValue = liveOut
                previewBox.isHidden = false
            } else {
                previewBox.isHidden = true
            }
        case .done:
            previewBox.isHidden = true
            let summary = worker.lastSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            if !summary.isEmpty {
                bodyLabel.textColor = WorkspaceTheme.text
                bodyLabel.stringValue = summary.count > 220 ? String(summary.prefix(220)) + "…" : summary
                bodyLabel.isHidden = false
            } else {
                bodyLabel.isHidden = true
            }
        case .error:
            previewBox.isHidden = true
            bodyLabel.textColor = WorkspaceTheme.attention
            bodyLabel.stringValue = worker.lastError ?? "Erreur d’exécution"
            bodyLabel.isHidden = false
        case .cancelled:
            previewBox.isHidden = true
            bodyLabel.isHidden = true
        }
        updateCardSurface()
    }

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
        guard card.frame.contains(pt) else { return }
        // Don't hijack clicks on the action buttons
        for btn in [stopButton, openChatableButton, openTerminalButton] where !btn.isHidden {
            let p = btn.convert(event.locationInWindow, from: nil)
            if btn.bounds.contains(p) { return }
        }
        onInspect?(worker, card)
    }

    private func updateCardSurface() {
        WorkspaceTheme.fill(card, color: isHovered ? WorkspaceTheme.selected : WorkspaceTheme.sidebar)
        let borderColor = worker.status == .running
            ? WorkspaceTheme.accent.withAlphaComponent(0.45)
            : WorkspaceTheme.border
        WorkspaceTheme.setBorder(card, color: borderColor)
    }

    @objc private func stopTapped() { onStop?(worker.id) }
    @objc private func openChatableTapped() { onOpenInChatable?(worker) }
    @objc private func openTerminalTapped() { onOpenInTerminal?(worker) }
}

// MARK: - Local Voice Bar & Settings Popover

final class CTOVoiceLevelMeterView: NSView {
    private let bars: [NSView]
    private var heightConstraints: [NSLayoutConstraint] = []

    override init(frame: NSRect) {
        bars = (0..<5).map { _ in NSView() }
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView(views: bars)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2.5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 18),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        for bar in bars {
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.wantsLayer = true
            bar.layer?.cornerRadius = 1.5
            WorkspaceTheme.fill(bar, color: WorkspaceTheme.accent)
            let h = bar.heightAnchor.constraint(equalToConstant: 4)
            heightConstraints.append(h)
            NSLayoutConstraint.activate([bar.widthAnchor.constraint(equalToConstant: 3), h])
        }
    }

    required init?(coder: NSCoder) { nil }

    func update(level: Float, activeColor: NSColor) {
        let clamped = max(0, min(1, level))
        let weights: [Float] = [0.55, 0.85, 1.0, 0.8, 0.5]
        for (idx, bar) in bars.enumerated() {
            WorkspaceTheme.fill(bar, color: activeColor)
            let h = CGFloat(4 + clamped * weights[idx] * 13)
            heightConstraints[idx].constant = h
        }
    }
}

final class CTOVoiceBarView: NSView {
    var onToggleMute: (() -> Void)?
    var onInterruptSpeech: (() -> Void)?
    var onToggleOverlay: (() -> Void)?
    var onOpenSettings: ((NSView) -> Void)?
    var onClose: (() -> Void)?

    private let levelMeter = CTOVoiceLevelMeterView()
    private let phaseLabel = WorkspaceTheme.label("À l’écoute…", size: 12, color: WorkspaceTheme.text, weight: .medium)
    private let transcriptLabel = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted, weight: .regular)
    private let interruptButton = WorkspaceButton(symbol: "speaker.slash", help: "Couper la voix de CTO", title: "Couper", symbolSize: 11)
    private let overlayButton = WorkspaceButton(symbol: "macwindow.on.rectangle", help: "Afficher ou masquer l’overlay flottant", symbolSize: 12)
    private let muteButton = WorkspaceButton(symbol: "mic.fill", help: "Mettre le micro en pause", symbolSize: 12)
    private let settingsButton = WorkspaceButton(symbol: "slider.horizontal.3", help: "Réglages vocaux locaux", symbolSize: 12)
    private let closeButton = WorkspaceButton(symbol: "xmark", help: "Quitter le mode vocal", symbolSize: 10.5)
    private var currentPhase: CTOVoicePhase = .off

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        refreshThemeColors()

        phaseLabel.setContentHuggingPriority(.required, for: .horizontal)
        transcriptLabel.lineBreakMode = .byTruncatingHead
        transcriptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        interruptButton.target = self
        interruptButton.action = #selector(interruptTapped)
        interruptButton.isHidden = true

        overlayButton.target = self
        overlayButton.action = #selector(overlayTapped)
        overlayButton.setAccessibilityIdentifier("chatable.voice.overlay")

        muteButton.target = self
        muteButton.action = #selector(muteTapped)
        muteButton.setAccessibilityIdentifier("chatable.voice.mute")

        settingsButton.target = self
        settingsButton.action = #selector(settingsTapped)
        settingsButton.setAccessibilityIdentifier("chatable.voice.settings")

        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.setAccessibilityIdentifier("chatable.voice.close")

        let leftStack = NSStackView(views: [levelMeter, phaseLabel, transcriptLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [interruptButton, overlayButton, muteButton, settingsButton, closeButton])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 4
        rightStack.detachesHiddenViews = true
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(leftStack)
        addSubview(rightStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40),
            leftStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            leftStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -10),
            rightStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            rightStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            overlayButton.widthAnchor.constraint(equalToConstant: 26),
            overlayButton.heightAnchor.constraint(equalToConstant: 26),
            muteButton.widthAnchor.constraint(equalToConstant: 26),
            muteButton.heightAnchor.constraint(equalToConstant: 26),
            settingsButton.widthAnchor.constraint(equalToConstant: 26),
            settingsButton.heightAnchor.constraint(equalToConstant: 26),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
            closeButton.heightAnchor.constraint(equalToConstant: 24),
        ])
        setAccessibilityIdentifier("chatable.voice.bar")
    }

    required init?(coder: NSCoder) { nil }

    func update(phase: CTOVoicePhase, isMuted: Bool) {
        currentPhase = phase
        phaseLabel.stringValue = phase.displayLabel
        switch phase {
        case .error:
            phaseLabel.textColor = WorkspaceTheme.attention
        case .userSpeaking, .dictationLocked, .assistantSpeaking:
            phaseLabel.textColor = WorkspaceTheme.accent
        default:
            phaseLabel.textColor = WorkspaceTheme.text
        }
        interruptButton.isHidden = phase != .assistantSpeaking
        muteButton.image = WorkspaceTheme.symbol(isMuted ? "mic.slash.fill" : "mic.fill", size: 12, weight: .medium, color: isMuted ? WorkspaceTheme.attention : WorkspaceTheme.text)
        muteButton.toolTip = isMuted ? "Reprendre le micro" : "Mettre le micro en pause"
        updateLevel(0)
    }

    func updateTranscript(_ text: String) {
        transcriptLabel.stringValue = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func updateLevel(_ level: Float) {
        let color: NSColor
        switch currentPhase {
        case .userSpeaking, .dictationLocked: color = WorkspaceTheme.accent
        case .assistantSpeaking: color = NSColor.systemGreen
        case .muted, .error: color = WorkspaceTheme.muted
        default: color = WorkspaceTheme.muted.withAlphaComponent(0.75)
        }
        levelMeter.update(level: level, activeColor: color)
    }

    func refreshThemeColors() {
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.accent.withAlphaComponent(0.35))
    }

    func updateOverlayActive(_ active: Bool) {
        overlayButton.contentTintColor = active ? WorkspaceTheme.accent : WorkspaceTheme.muted
    }

    @objc private func muteTapped() { onToggleMute?() }
    @objc private func interruptTapped() { onInterruptSpeech?() }
    @objc private func overlayTapped() { onToggleOverlay?() }
    @objc private func settingsTapped() { onOpenSettings?(settingsButton) }
    @objc private func closeTapped() { onClose?() }
}

final class CTOVoiceSettingsController: NSViewController, NSTextFieldDelegate {
    var onPreferencesChanged: ((CTOVoicePreferences) -> Void)?
    var onKeyCaptureActiveChanged: ((Bool) -> Void)?
    var onPreviewVoice: (() -> Void)?
    var canPreviewVoice = false
    static let preferredSize = NSSize(width: 390, height: 442)
    var onInstallRuntime: ((@escaping @Sendable (String) -> Void, @escaping @Sendable (Bool, String) -> Void) -> Void)?

    private var preferences: CTOVoicePreferences
    private var capabilities: CTOVoiceCapabilities

    private let triggerPopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let keyBindButton = WorkspaceButton("", emphasized: false)
    private let doubleTapCheckbox = NSButton(checkboxWithTitle: "Double-appui pour dicter sans maintenir la touche", target: nil, action: nil)
    private let reviewPopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let overlayCheckbox = NSButton(checkboxWithTitle: "Afficher l’overlay flottant sur tout l’écran", target: nil, action: nil)
    private let sttPopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let ttsPopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let voicePopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let previewButton = WorkspaceButton(symbol: "play.fill", help: "Écouter cette voix", symbolSize: 11)
    private let silencePopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let vocabField = NSTextField()
    private let statusLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .regular)
    private let installButton = WorkspaceButton("Installer le moteur local", emphasized: false)
    private var isCapturingKey = false
    private var captureMonitor: Any?

    init(preferences: CTOVoicePreferences, capabilities: CTOVoiceCapabilities) {
        self.preferences = preferences
        self.capabilities = capabilities
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        stopKeyCapture()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopKeyCapture()
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: Self.preferredSize))
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        view = root

        let title = WorkspaceTheme.label("Mode vocal local", size: 13.5, color: WorkspaceTheme.text, weight: .semibold)

        for mode in CTOVoiceTriggerMode.allCases {
            triggerPopup.addItem(withTitle: mode.title)
            triggerPopup.lastItem?.representedObject = mode.rawValue
        }
        triggerPopup.target = self
        triggerPopup.action = #selector(changed)

        keyBindButton.target = self
        keyBindButton.action = #selector(toggleKeyCaptureTapped)
        keyBindButton.toolTip = "Cliquez puis appuyez sur la touche à maintenir pour parler (ex. Option droite, Fn, F5…)"

        doubleTapCheckbox.target = self
        doubleTapCheckbox.action = #selector(changed)
        doubleTapCheckbox.font = WorkspaceTheme.ui(12)
        doubleTapCheckbox.toolTip = "Ensuite, un appui envoie et un double-appui annule"
        doubleTapCheckbox.setAccessibilityIdentifier("chatable.voice.doubleTap")

        for mode in CTOVoiceReviewMode.allCases {
            reviewPopup.addItem(withTitle: mode.title)
            reviewPopup.lastItem?.representedObject = mode.rawValue
        }
        reviewPopup.target = self
        reviewPopup.action = #selector(changed)

        overlayCheckbox.target = self
        overlayCheckbox.action = #selector(changed)
        overlayCheckbox.font = WorkspaceTheme.ui(12)

        for mode in CTOVoiceSTTMode.allCases {
            sttPopup.addItem(withTitle: mode.title)
            sttPopup.lastItem?.representedObject = mode.rawValue
        }
        sttPopup.target = self
        sttPopup.action = #selector(changed)

        for mode in CTOVoiceTTSMode.allCases {
            ttsPopup.addItem(withTitle: mode.title)
            ttsPopup.lastItem?.representedObject = mode.rawValue
        }
        ttsPopup.target = self
        ttsPopup.action = #selector(changed)

        voicePopup.target = self
        voicePopup.action = #selector(changed)
        previewButton.target = self
        previewButton.action = #selector(previewTapped)
        previewButton.isEnabled = canPreviewVoice

        for (label, seconds) in [("Rapide (0,8 s)", 0.8), ("Naturel (1,1 s)", 1.1), ("Posé (1,6 s)", 1.6)] {
            silencePopup.addItem(withTitle: label)
            silencePopup.lastItem?.representedObject = seconds
        }
        silencePopup.target = self
        silencePopup.action = #selector(changed)

        vocabField.placeholderString = "Ex: Termiable, Peekaboo, Brefgo, Kipilote…"
        vocabField.font = WorkspaceTheme.ui(11.5)
        vocabField.delegate = self

        statusLabel.maximumNumberOfLines = 2
        statusLabel.lineBreakMode = .byWordWrapping

        installButton.target = self
        installButton.action = #selector(installTapped)

        let stack = NSStackView(views: [
            title,
            row("Déclenchement", triggerPopup),
            row("Touche PTT", keyBindButton),
            doubleTapCheckbox,
            row("Envoi dictée", reviewPopup),
            overlayCheckbox,
            row("Transcription", sttPopup),
            row("Synthèse vocale", ttsPopup),
            row("Voix", voicePopup, previewButton),
            row("Envoi silence", silencePopup),
            row("Mots techniques", vocabField),
            statusLabel,
            installButton,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -12),
        ])
        for child in stack.arrangedSubviews where child !== title && child !== installButton {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        syncControls()
    }

    private static func displayName(forKokoroVoice id: String) -> String {
        switch id {
        case "ff_siwis": return "Siwis (Français — recommandé)"
        case "af_heart": return "Heart (Anglais US)"
        case "am_michael": return "Michael (Anglais US)"
        case "bf_emma": return "Emma (Anglais UK)"
        case "bm_george": return "George (Anglais UK)"
        default:
            if id.hasPrefix("ff_") || id.hasPrefix("fm_") {
                return "\(id) (Français)"
            }
            if id.hasPrefix("af_") || id.hasPrefix("am_") {
                return "\(id) (Anglais US)"
            }
            if id.hasPrefix("bf_") || id.hasPrefix("bm_") {
                return "\(id) (Anglais UK)"
            }
            return id
        }
    }

    private func populateVoices() {
        let voices: [(id: String, title: String)]
        switch preferences.ttsMode {
        case .natural:
            let ids = capabilities.naturalVoices.isEmpty ? ["claire", "hugo"] : capabilities.naturalVoices
            voices = ids.map { ($0, $0.capitalized) }
        case .kokoro:
            var ids = capabilities.kokoroVoices.isEmpty
                ? ["ff_siwis", "af_heart", "am_michael", "bf_emma", "bm_george"]
                : capabilities.kokoroVoices
            if !ids.contains("ff_siwis") { ids.insert("ff_siwis", at: 0) }
            voices = ids.map { ($0, Self.displayName(forKokoroVoice: $0)) }
        case .appleNative:
            voices = []
        }
        voicePopup.removeAllItems()
        for voice in voices {
            voicePopup.addItem(withTitle: voice.title)
            voicePopup.lastItem?.representedObject = voice.id
        }
        voicePopup.isEnabled = !voices.isEmpty
        let selected = preferences.ttsMode == .natural ? preferences.naturalVoice : preferences.kokoroVoice
        if let index = voices.firstIndex(where: { $0.id == selected }) { voicePopup.selectItem(at: index) }
    }

    @objc private func previewTapped() { onPreviewVoice?() }

    private func row(_ label: String, _ controls: NSView...) -> NSView {
        let l = WorkspaceTheme.label(label, size: 11.5, color: WorkspaceTheme.muted, weight: .medium)
        l.setContentHuggingPriority(.required, for: .horizontal)
        let h = NSStackView(views: [l] + controls)
        h.orientation = .horizontal
        h.alignment = .centerY
        h.spacing = 8
        return h
    }

    private func syncControls() {
        if let idx = triggerPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == preferences.triggerMode.rawValue }) {
            triggerPopup.selectItem(at: idx)
        }
        if let idx = reviewPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == preferences.reviewMode.rawValue }) {
            reviewPopup.selectItem(at: idx)
        }
        overlayCheckbox.state = preferences.showFloatingOverlay ? .on : .off
        if let idx = sttPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == preferences.sttMode.rawValue }) {
            sttPopup.selectItem(at: idx)
        }
        if let idx = ttsPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == preferences.ttsMode.rawValue }) {
            ttsPopup.selectItem(at: idx)
        }
        populateVoices()
        if let idx = silencePopup.itemArray.firstIndex(where: { abs((($0.representedObject as? Double) ?? 0) - preferences.silenceDuration) < 0.15 }) {
            silencePopup.selectItem(at: idx)
        }
        if vocabField.stringValue != preferences.customVocabulary {
            vocabField.stringValue = preferences.customVocabulary
        }

        let isPTT = preferences.triggerMode == .pushToTalk
        keyBindButton.isEnabled = isPTT
        doubleTapCheckbox.isEnabled = isPTT
        doubleTapCheckbox.state = preferences.doubleTapToLock ? .on : .off
        keyBindButton.title = isCapturingKey ? "Appuyez sur une touche…" : preferences.pushToTalkKey.displayLabel
        silencePopup.isEnabled = !isPTT

        var parts: [String] = []
        parts.append(capabilities.sileroVAD ? "Silero VAD actif" : "VAD énergie (repli)")
        parts.append(capabilities.naturalVoice ? "Voix naturelle prête" : "Voix naturelle non installée")
        parts.append(capabilities.whisperTurbo ? "Whisper Turbo prêt" : "Whisper non installé")
        statusLabel.stringValue = parts.joined(separator: " · ")
        installButton.isHidden = capabilities.sileroVAD && capabilities.naturalVoice && capabilities.whisperTurbo
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        preferences.customVocabulary = vocabField.stringValue
        onPreferencesChanged?(preferences)
    }

    @objc private func toggleKeyCaptureTapped() {
        if isCapturingKey {
            stopKeyCapture()
            syncControls()
            return
        }
        isCapturingKey = true
        onKeyCaptureActiveChanged?(true)
        syncControls()
        captureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self, self.isCapturingKey else { return event }
            if event.type == .keyDown && event.keyCode == 53 {
                self.stopKeyCapture()
                self.syncControls()
                return nil
            }
            if let captured = CTOVoiceKeyBinding.capture(from: event) {
                self.preferences.pushToTalkKey = captured
                self.stopKeyCapture()
                self.onPreferencesChanged?(self.preferences)
                self.syncControls()
                return event.type == .keyDown ? nil : event
            }
            return event
        }
    }

    private func stopKeyCapture() {
        if let monitor = captureMonitor {
            NSEvent.removeMonitor(monitor)
            captureMonitor = nil
        }
        if isCapturingKey {
            isCapturingKey = false
            onKeyCaptureActiveChanged?(false)
        }
    }

    @objc private func changed() {
        if let raw = triggerPopup.selectedItem?.representedObject as? String, let mode = CTOVoiceTriggerMode(rawValue: raw) {
            preferences.triggerMode = mode
        }
        if let raw = reviewPopup.selectedItem?.representedObject as? String, let mode = CTOVoiceReviewMode(rawValue: raw) {
            preferences.reviewMode = mode
        }
        preferences.doubleTapToLock = (doubleTapCheckbox.state == .on)
        preferences.showFloatingOverlay = (overlayCheckbox.state == .on)
        if let raw = sttPopup.selectedItem?.representedObject as? String, let mode = CTOVoiceSTTMode(rawValue: raw) {
            preferences.sttMode = mode
        }
        // Read the voice before the engine: the menu still lists the voices of the previous engine.
        if let voice = voicePopup.selectedItem?.representedObject as? String {
            if preferences.ttsMode == .natural { preferences.naturalVoice = voice } else { preferences.kokoroVoice = voice }
        }
        if let raw = ttsPopup.selectedItem?.representedObject as? String, let mode = CTOVoiceTTSMode(rawValue: raw) {
            preferences.ttsMode = mode
        }
        if let sec = silencePopup.selectedItem?.representedObject as? Double {
            preferences.silenceDuration = sec
        }
        preferences.customVocabulary = vocabField.stringValue
        syncControls()
        onPreferencesChanged?(preferences)
    }

    @objc private func installTapped() {
        installButton.isEnabled = false
        statusLabel.stringValue = "Installation du moteur vocal local…"
        onInstallRuntime?({ [weak self] line in
            self?.statusLabel.stringValue = line
        }, { [weak self] ok, msg in
            self?.installButton.isEnabled = true
            self?.statusLabel.stringValue = msg
            if ok {
                self?.installButton.isHidden = true
            }
        })
    }
}

// MARK: - CTO Folders & Remote SSH Scope Popover

final class CTOScopePopoverController: NSViewController {
    struct ExistingProjectOption {
        let name: String
        let path: String
        let connectionID: UUID?
        let connectionName: String?
    }

    var onChangePrimaryLocalDirectory: ((String) -> Void)?
    var onAddTarget: ((CTOScopeTarget) -> Void)?
    var onRemoveTarget: ((UUID) -> Void)?
    var onPickRemoteFolder: ((SSHConnection, @escaping (String) -> Void) -> Void)?

    private var primaryDirectory: String
    private let primaryConnectionName: String?
    private var targets: [CTOScopeTarget]
    private let connections: [SSHConnection]
    private let existingProjects: [ExistingProjectOption]

    private let primaryPathLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.text, weight: .medium)
    private let listStack = NSStackView()
    private let emptyTargetsLabel = WorkspaceTheme.label("Aucun dossier supplémentaire.", size: 11, color: WorkspaceTheme.muted, weight: .regular)
    private let addSSHButton = WorkspaceButton("Dossier SSH…", emphasized: false)
    private let addProjectButton = WorkspaceButton("Projet Termiable…", emphasized: false)

    init(
        primaryDirectory: String,
        primaryConnectionName: String?,
        targets: [CTOScopeTarget],
        connections: [SSHConnection],
        existingProjects: [ExistingProjectOption]
    ) {
        self.primaryDirectory = primaryDirectory
        self.primaryConnectionName = primaryConnectionName
        self.targets = targets
        self.connections = connections
        self.existingProjects = existingProjects
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        view = root

        let headerTitle = WorkspaceTheme.label("Dossiers autorisés pour CTO", size: 13.5, color: WorkspaceTheme.text, weight: .semibold)

        let primarySectionLabel = WorkspaceTheme.label("Dossier principal", size: 11, color: WorkspaceTheme.muted, weight: .medium)
        primaryPathLabel.lineBreakMode = .byTruncatingMiddle
        primaryPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let changePrimaryButton = WorkspaceButton("Changer…", emphasized: false)
        changePrimaryButton.target = self
        changePrimaryButton.action = #selector(changePrimaryLocalTapped)
        changePrimaryButton.isHidden = primaryConnectionName != nil

        let primaryRow = NSStackView(views: [primaryPathLabel, changePrimaryButton])
        primaryRow.orientation = .horizontal
        primaryRow.alignment = .centerY
        primaryRow.spacing = 8

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        let extrasLabel = WorkspaceTheme.label("Dossiers supplémentaires (locaux & SSH)", size: 11, color: WorkspaceTheme.muted, weight: .medium)

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 6
        listStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = ChatFlippedDocumentView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(listStack)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = docView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let addLocalButton = WorkspaceButton("Dossier local…", emphasized: false)
        addLocalButton.target = self
        addLocalButton.action = #selector(addLocalFolderTapped)

        addSSHButton.target = self
        addSSHButton.action = #selector(addSSHFolderTapped)
        addSSHButton.isEnabled = !connections.isEmpty
        addSSHButton.toolTip = connections.isEmpty ? "Configure une machine SSH dans Termiable pour ajouter un dossier distant." : nil

        addProjectButton.target = self
        addProjectButton.action = #selector(addExistingProjectTapped)
        addProjectButton.isHidden = existingProjects.isEmpty

        let addRow = NSStackView(views: [addLocalButton, addSSHButton, addProjectButton])
        addRow.orientation = .horizontal
        addRow.alignment = .centerY
        addRow.spacing = 6
        addRow.detachesHiddenViews = true

        let main = NSStackView(views: [
            headerTitle,
            primarySectionLabel,
            primaryRow,
            divider,
            extrasLabel,
            scroll,
            addRow,
        ])
        main.orientation = .vertical
        main.alignment = .leading
        main.spacing = 8
        main.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(main)

        NSLayoutConstraint.activate([
            main.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            main.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            main.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            main.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),

            primaryRow.widthAnchor.constraint(equalTo: main.widthAnchor),
            divider.widthAnchor.constraint(equalTo: main.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: main.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),

            docView.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            docView.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            docView.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            docView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),

            listStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: docView.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
        ])

        refresh()
    }

    private func refresh() {
        if let conn = primaryConnectionName {
            primaryPathLabel.stringValue = "\(conn) · \(primaryDirectory)"
        } else {
            primaryPathLabel.stringValue = primaryDirectory
        }
        primaryPathLabel.toolTip = primaryDirectory

        for sub in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        if targets.isEmpty {
            listStack.addArrangedSubview(emptyTargetsLabel)
            return
        }

        for target in targets {
            let row = makeTargetRow(target)
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
    }

    private func makeTargetRow(_ target: CTOScopeTarget) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 7
        box.layer?.borderWidth = 1
        WorkspaceTheme.fill(box, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(box, color: WorkspaceTheme.border)

        let icon = NSImageView()
        icon.image = WorkspaceTheme.symbol(target.isRemote ? "network" : "folder", size: 11.5, weight: .medium, color: target.isRemote ? WorkspaceTheme.accent : WorkspaceTheme.muted)
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let nameLabel = WorkspaceTheme.label(target.label, size: 12, color: WorkspaceTheme.text, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        let pathLabel = WorkspaceTheme.label(target.displaySubtitle, size: 10.5, color: WorkspaceTheme.muted, weight: .regular)
        pathLabel.lineBreakMode = .byTruncatingMiddle

        let textCol = NSStackView(views: [nameLabel, pathLabel])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 1

        let removeBtn = WorkspaceButton(symbol: "xmark", help: "Retirer ce dossier", symbolSize: 10)
        removeBtn.identifier = NSUserInterfaceItemIdentifier(target.id.uuidString)
        removeBtn.target = self
        removeBtn.action = #selector(removeTargetTapped(_:))

        let row = NSStackView(views: [icon, textCol, removeBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 9),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
            removeBtn.widthAnchor.constraint(equalToConstant: 22),
            removeBtn.heightAnchor.constraint(equalToConstant: 22),
        ])
        return box
    }

    @objc private func changePrimaryLocalTapped() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: (primaryDirectory as NSString).expandingTildeInPath)
        panel.prompt = "Choisir"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        primaryDirectory = url.path
        onChangePrimaryLocalDirectory?(url.path)
        refresh()
    }

    @objc private func addLocalFolderTapped() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Ajouter"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let target = CTOScopeTarget(directory: url.path)
            if !targets.contains(where: { $0.connectionID == nil && $0.directory == target.directory }) {
                targets.append(target)
                onAddTarget?(target)
            }
        }
        refresh()
    }

    @objc private func addSSHFolderTapped() {
        guard !connections.isEmpty else { return }
        let menu = NSMenu(title: "Machine SSH")
        for conn in connections {
            let item = NSMenuItem(title: conn.name, action: #selector(pickRemoteMachine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = conn
            item.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: addSSHButton.bounds.height + 4), in: addSSHButton)
    }

    @objc private func pickRemoteMachine(_ sender: NSMenuItem) {
        guard let conn = sender.representedObject as? SSHConnection else { return }
        onPickRemoteFolder?(conn) { [weak self] chosenPath in
            guard let self else { return }
            let target = CTOScopeTarget(directory: chosenPath, connectionID: conn.id, connectionName: conn.name)
            if !self.targets.contains(where: { $0.connectionID == conn.id && $0.directory == target.directory }) {
                self.targets.append(target)
                self.onAddTarget?(target)
                self.refresh()
            }
        }
    }

    @objc private func addExistingProjectTapped() {
        guard !existingProjects.isEmpty else { return }
        let menu = NSMenu(title: "Projets Termiable")
        for proj in existingProjects {
            let suffix = proj.connectionName.map { " (\($0))" } ?? ""
            let item = NSMenuItem(title: "\(proj.name)\(suffix)", action: #selector(selectExistingProject(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = proj
            item.image = NSImage(systemSymbolName: proj.connectionID == nil ? "folder" : "network", accessibilityDescription: nil)
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: addProjectButton.bounds.height + 4), in: addProjectButton)
    }

    @objc private func selectExistingProject(_ sender: NSMenuItem) {
        guard let proj = sender.representedObject as? ExistingProjectOption else { return }
        let target = CTOScopeTarget(
            label: proj.connectionName.map { "\($0):\(proj.name)" } ?? proj.name,
            directory: proj.path,
            connectionID: proj.connectionID,
            connectionName: proj.connectionName
        )
        if !targets.contains(where: { $0.connectionID == target.connectionID && $0.directory == target.directory }) {
            targets.append(target)
            onAddTarget?(target)
            refresh()
        }
    }

    @objc private func removeTargetTapped(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
        targets.removeAll { $0.id == id }
        onRemoveTarget?(id)
        refresh()
    }
}

// MARK: - CTO Screen Access (Peekaboo) Popover

final class CTOScreenAccessPopoverController: NSViewController {
    var onSelectMode: ((CTOScreenAccessMode) -> Void)?

    private var mode: CTOScreenAccessMode
    private var status: CTOPeekabooStatus

    private let modeControl = NSSegmentedControl(labels: ["Off", "Voir", "Contrôler"], trackingMode: .selectOne, target: nil, action: nil)
    private let binaryLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .regular)
    private let screenPermLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.text, weight: .regular)
    private let screenPermButton = WorkspaceButton("Autoriser…", emphasized: false)
    private let axPermLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.text, weight: .regular)
    private let axPermButton = WorkspaceButton("Autoriser…", emphasized: false)
    private let refreshButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Vérifier les permissions", symbolSize: 11)

    init(mode: CTOScreenAccessMode, status: CTOPeekabooStatus) {
        self.mode = mode
        self.status = status
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 210))
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        view = root

        let title = WorkspaceTheme.label("Écran macOS (Peekaboo)", size: 13.5, color: WorkspaceTheme.text, weight: .semibold)
        refreshButton.target = self
        refreshButton.action = #selector(refreshStatusTapped)
        let headerRow = NSStackView(views: [title, NSView(), refreshButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY

        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.segmentStyle = .rounded

        binaryLabel.lineBreakMode = .byTruncatingMiddle

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        screenPermButton.target = self
        screenPermButton.action = #selector(openScreenRecordingSettings)
        let screenRow = NSStackView(views: [screenPermLabel, NSView(), screenPermButton])
        screenRow.orientation = .horizontal
        screenRow.alignment = .centerY

        axPermButton.target = self
        axPermButton.action = #selector(openAccessibilitySettings)
        let axRow = NSStackView(views: [axPermLabel, NSView(), axPermButton])
        axRow.orientation = .horizontal
        axRow.alignment = .centerY

        let stack = NSStackView(views: [headerRow, modeControl, binaryLabel, divider, screenRow, axRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -12),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            modeControl.widthAnchor.constraint(equalTo: stack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            screenRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            axRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            refreshButton.widthAnchor.constraint(equalToConstant: 24),
            refreshButton.heightAnchor.constraint(equalToConstant: 24),
        ])

        render()
    }

    private func render() {
        switch mode {
        case .off: modeControl.selectedSegment = 0
        case .viewOnly: modeControl.selectedSegment = 1
        case .control: modeControl.selectedSegment = 2
        }

        if let exe = status.executablePath {
            binaryLabel.stringValue = "Peekaboo prêt · \(exe)"
            binaryLabel.textColor = WorkspaceTheme.muted
        } else {
            binaryLabel.stringValue = "Peekaboo introuvable (brew install openclaw/tap/peekaboo)"
            binaryLabel.textColor = WorkspaceTheme.attention
        }

        screenPermLabel.stringValue = status.screenRecordingGranted
            ? "● Enregistrement d’écran : autorisé"
            : "○ Enregistrement d’écran : requis (relancer après activation)"
        screenPermLabel.textColor = status.screenRecordingGranted ? WorkspaceTheme.text : WorkspaceTheme.attention
        screenPermButton.isHidden = status.screenRecordingGranted

        axPermLabel.stringValue = status.accessibilityGranted
            ? "● Accessibilité : autorisé"
            : "○ Accessibilité : requis pour contrôler"
        axPermLabel.textColor = status.accessibilityGranted ? WorkspaceTheme.text : WorkspaceTheme.muted
        axPermButton.isHidden = status.accessibilityGranted
    }

    @objc private func modeChanged() {
        let next: CTOScreenAccessMode
        switch modeControl.selectedSegment {
        case 1: next = .viewOnly
        case 2: next = .control
        default: next = .off
        }
        mode = next
        if next != .off && !status.screenRecordingGranted {
            CGRequestScreenCaptureAccess()
        }
        onSelectMode?(next)
        render()
    }

    @objc private func refreshStatusTapped() {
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
