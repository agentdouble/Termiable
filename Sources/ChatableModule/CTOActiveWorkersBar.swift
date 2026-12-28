import AppKit
import AppUI

/// Workers running or waiting for the user, one card each. Disappears when there is none.
final class CTOActiveWorkersBar: NSView {
    var onSelect: ((CTOWorkerRecord, NSView) -> Void)?
    var onStop: ((UUID) -> Void)?
    var onRelaunch: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?

    private(set) var cards: [CTOActiveWorkerCard] = []
    private let scrollView = NSScrollView()
    private let row = NSStackView()
    private let divider = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Agents en cours")
        setAccessibilityIdentifier("chatable.cto.activeWorkers")

        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = row
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        addSubview(divider)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 74),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: divider.topAnchor),
            row.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            row.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            row.heightAnchor.constraint(equalTo: scrollView.contentView.heightAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// Cards are kept across updates: several arrive per second, and one must not swallow a click or a hover.
    func update(workers: [CTOWorkerRecord]) {
        let open = workers.open
        isHidden = open.isEmpty
        if cards.map(\.worker.id) == open.map(\.id) {
            zip(cards, open).forEach { $0.update(worker: $1) }
            return
        }
        let known = Dictionary(uniqueKeysWithValues: cards.map { ($0.worker.id, $0) })
        cards.forEach { $0.removeFromSuperview() }
        cards = open.map { worker in
            let card = known[worker.id] ?? makeCard(worker)
            card.update(worker: worker)
            row.addArrangedSubview(card)
            return card
        }
    }

    private func makeCard(_ worker: CTOWorkerRecord) -> CTOActiveWorkerCard {
        let id = worker.id
        let card = CTOActiveWorkerCard(worker: worker)
        card.onPress = { [weak self, weak card] in
            if let card { self?.onSelect?(card.worker, card) }
        }
        card.onStop = { [weak self] in self?.onStop?(id) }
        card.onRelaunch = { [weak self] in self?.onRelaunch?(id) }
        card.onClose = { [weak self] in self?.onClose?(id) }
        return card
    }
}

final class CTOActiveWorkerCard: CTOWorkerSurface {
    var onStop: (() -> Void)?
    var onRelaunch: (() -> Void)?
    var onClose: (() -> Void)?

    private(set) var worker: CTOWorkerRecord
    let stopButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter l’agent", symbolSize: 10)
    let relaunchButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Relancer", symbolSize: 11)
    let closeButton = WorkspaceButton(symbol: "xmark", help: "Clôturer", symbolSize: 10)
    private let signView = ActivitySignView()
    private let nameLabel = WorkspaceTheme.label("", size: 12, weight: .semibold)
    let modelLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let detailLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)

    init(worker: CTOWorkerRecord) {
        self.worker = worker
        super.init(cornerRadius: 9)
        layer?.borderWidth = 1
        setAccessibilityIdentifier("chatable.cto.activeWorker.\(worker.id.uuidString)")

        for label in [nameLabel, modelLabel, detailLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        for (button, action) in [(stopButton, #selector(stopTapped)), (relaunchButton, #selector(relaunchTapped)), (closeButton, #selector(closeTapped))] {
            button.target = self
            button.action = action
        }
        let text = NSStackView(views: [nameLabel, modelLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let row = NSStackView(views: [signView, text, NSView(), stopButton, relaunchButton, closeButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 2
        row.setCustomSpacing(9, after: signView)
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            // Fixed: the activity text changes constantly and must not move the neighbours.
            widthAnchor.constraint(equalToConstant: 256),
            heightAnchor.constraint(equalToConstant: 58),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])
        update(worker: worker)
    }

    required init?(coder: NSCoder) { nil }

    func update(worker: CTOWorkerRecord) {
        self.worker = worker
        signView.sign = worker.sign
        nameLabel.stringValue = worker.name
        modelLabel.stringValue = worker.modelDisplay
        detailLabel.stringValue = worker.headline
        detailLabel.textColor = worker.status == .error ? WorkspaceTheme.attention : WorkspaceTheme.muted
        let running = worker.status == .running
        stopButton.isHidden = !running
        relaunchButton.isHidden = running
        closeButton.isHidden = running
        toolTip = ([worker.name, worker.metaParts.joined(separator: " · ")] + [worker.lastError].compactMap { running ? nil : $0 })
            .joined(separator: "\n")
        setAccessibilityLabel("\(worker.name), \(worker.statusTitle), \(worker.modelDisplay)")
        setAccessibilityChildren([running ? [stopButton] : [relaunchButton, closeButton]].flatMap { $0 })
        hoverChanged()
    }

    override func hoverChanged() {
        WorkspaceTheme.fill(self, color: isHovered ? WorkspaceTheme.selected : WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: worker.status == .error ? WorkspaceTheme.attention.withAlphaComponent(0.45) : WorkspaceTheme.border)
    }

    @objc private func stopTapped() { onStop?() }
    @objc private func relaunchTapped() { onRelaunch?() }
    @objc private func closeTapped() { onClose?() }
}
