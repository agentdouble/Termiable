import AppKit
import AppUI
import RemoteSSH

/// Workers running or waiting for the user, one card each. Disappears when there is none.
final class CTOActiveWorkersBar: NSView {
    var onSelect: ((CTOWorkerRecord, NSView) -> Void)?
    var onStop: ((UUID) -> Void)?
    var onRelaunch: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var machineColor: ((CTOWorkerRecord) -> NSColor)?

    private(set) var cards: [CTOActiveWorkerCard] = []
    var nowProvider: () -> Date = Date.init
    var isElapsedTimerRunning: Bool { elapsedTimer != nil }
    nonisolated(unsafe) private var elapsedTimer: Timer?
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

    deinit {
        elapsedTimer?.invalidate()
    }

    /// Cards are kept across updates: several arrive per second, and one must not swallow a click or a hover.
    func update(workers: [CTOWorkerRecord]) {
        let open = workers.open
        let now = nowProvider()
        isHidden = open.isEmpty
        if cards.map(\.worker.id) == open.map(\.id) {
            zip(cards, open).forEach { $0.update(worker: $1, machineColor: resolveMachineColor(for: $1), now: now) }
            syncElapsedTimer()
            return
        }
        let known = Dictionary(uniqueKeysWithValues: cards.map { ($0.worker.id, $0) })
        cards.forEach { $0.removeFromSuperview() }
        cards = open.map { worker in
            let color = resolveMachineColor(for: worker)
            let card = known[worker.id] ?? makeCard(worker, machineColor: color, now: now)
            card.update(worker: worker, machineColor: color, now: now)
            row.addArrangedSubview(card)
            return card
        }
        syncElapsedTimer()
    }

    func refreshMachineColors() {
        let now = nowProvider()
        for card in cards {
            card.update(worker: card.worker, machineColor: resolveMachineColor(for: card.worker), now: now)
        }
    }

    func refreshElapsedDurations(now: Date? = nil) {
        let timestamp = now ?? nowProvider()
        for card in cards where card.worker.status == .running {
            card.refreshElapsed(now: timestamp)
        }
    }

    private func syncElapsedTimer() {
        let hasRunning = cards.contains { $0.worker.status == .running }
        if hasRunning {
            guard elapsedTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleElapsedTick()
                }
            }
            timer.tolerance = 0.2
            RunLoop.main.add(timer, forMode: .common)
            elapsedTimer = timer
        } else {
            stopElapsedTimer()
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func handleElapsedTick() {
        guard cards.contains(where: { $0.worker.status == .running }) else {
            stopElapsedTimer()
            return
        }
        refreshElapsedDurations()
    }

    private func resolveMachineColor(for worker: CTOWorkerRecord) -> NSColor {
        machineColor?(worker) ?? WorkspaceMachineAccent.color(
            forConnectionID: worker.connectionID,
            name: worker.connectionName,
            in: []
        )
    }

    private func makeCard(_ worker: CTOWorkerRecord, machineColor: NSColor, now: Date) -> CTOActiveWorkerCard {
        let id = worker.id
        let card = CTOActiveWorkerCard(worker: worker, machineColor: machineColor, now: now)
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
    private(set) var machineAccentColor: NSColor
    let stopButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter l’agent", symbolSize: 10)
    let relaunchButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Relancer", symbolSize: 11)
    let closeButton = WorkspaceButton(symbol: "xmark", help: "Clôturer", symbolSize: 10)
    private let machineAccentBar = NSView()
    private let signView = ActivitySignView()
    private let nameLabel = WorkspaceTheme.label("", size: 12, weight: .semibold)
    let elapsedLabel = WorkspaceTheme.label("", size: 10.5, color: WorkspaceTheme.muted)
    let modelLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let detailLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)

    init(
        worker: CTOWorkerRecord,
        machineColor: NSColor? = nil,
        now: Date = Date()
    ) {
        self.worker = worker
        self.machineAccentColor = machineColor ?? WorkspaceMachineAccent.color(
            forConnectionID: worker.connectionID,
            name: worker.connectionName,
            in: []
        )
        super.init(cornerRadius: 9)
        layer?.borderWidth = 1
        setAccessibilityIdentifier("chatable.cto.activeWorker.\(worker.id.uuidString)")

        machineAccentBar.translatesAutoresizingMaskIntoConstraints = false
        machineAccentBar.wantsLayer = true
        machineAccentBar.layer?.cornerRadius = 1.5
        addSubview(machineAccentBar)

        for label in [nameLabel, modelLabel, detailLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        elapsedLabel.alignment = .right
        elapsedLabel.lineBreakMode = .byClipping
        elapsedLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        elapsedLabel.setContentHuggingPriority(.required, for: .horizontal)
        elapsedLabel.setAccessibilityIdentifier("chatable.cto.activeWorker.elapsed")

        for (button, action) in [(stopButton, #selector(stopTapped)), (relaunchButton, #selector(relaunchTapped)), (closeButton, #selector(closeTapped))] {
            button.target = self
            button.action = action
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        signView.setContentHuggingPriority(.required, for: .horizontal)
        signView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerRow = NSStackView(views: [nameLabel, elapsedLabel])
        headerRow.orientation = .horizontal
        headerRow.distribution = .fill
        headerRow.alignment = .firstBaseline
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let text = NSStackView(views: [headerRow, modelLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [signView, text, stopButton, relaunchButton, closeButton])
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = 2
        row.setCustomSpacing(9, after: signView)
        row.setCustomSpacing(4, after: text)
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            // Fixed: the activity text changes constantly and must not move the neighbours.
            widthAnchor.constraint(equalToConstant: 256),
            heightAnchor.constraint(equalToConstant: 58),
            machineAccentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            machineAccentBar.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            machineAccentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            machineAccentBar.widthAnchor.constraint(equalToConstant: 3),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            headerRow.widthAnchor.constraint(equalTo: text.widthAnchor),
        ])
        update(worker: worker, machineColor: self.machineAccentColor, now: now)
    }

    required init?(coder: NSCoder) { nil }

    func update(worker: CTOWorkerRecord, machineColor: NSColor? = nil, now: Date = Date()) {
        self.worker = worker
        if let machineColor {
            self.machineAccentColor = machineColor
        }
        signView.sign = worker.sign
        nameLabel.stringValue = worker.name
        let elapsedText = worker.elapsedDisplay(at: now)
        if elapsedLabel.stringValue != elapsedText {
            elapsedLabel.stringValue = elapsedText
        }
        modelLabel.stringValue = worker.modelDisplay
        detailLabel.stringValue = worker.headline
        detailLabel.textColor = worker.status == .error ? WorkspaceTheme.attention : WorkspaceTheme.muted
        let running = worker.status == .running
        stopButton.isHidden = !running
        relaunchButton.isHidden = running
        closeButton.isHidden = running
        toolTip = ([worker.name, worker.metaParts.joined(separator: " · ")] + [worker.lastError].compactMap { running ? nil : $0 })
            .joined(separator: "\n")
        setAccessibilityLabel("\(worker.name), \(worker.statusTitle), \(worker.modelDisplay), \(elapsedText)")
        setAccessibilityChildren([running ? [stopButton] : [relaunchButton, closeButton]].flatMap { $0 })
        hoverChanged()
    }

    func refreshElapsed(now: Date = Date()) {
        let elapsedText = worker.elapsedDisplay(at: now)
        if elapsedLabel.stringValue != elapsedText {
            elapsedLabel.stringValue = elapsedText
        }
    }

    override func hoverChanged() {
        WorkspaceTheme.fill(
            self,
            color: WorkspaceMachineAccent.tintedSurface(
                base: WorkspaceTheme.sidebar,
                accent: machineAccentColor,
                nightFraction: isHovered ? 0.15 : 0.075,
                dayFraction: isHovered ? 0.12 : 0.06
            )
        )
        WorkspaceTheme.setBorder(
            self,
            color: worker.status == .error
                ? WorkspaceTheme.attention.withAlphaComponent(0.55)
                : WorkspaceMachineAccent.tintedBorder(
                    accent: machineAccentColor,
                    nightAlpha: isHovered ? 0.62 : 0.36,
                    dayAlpha: isHovered ? 0.52 : 0.30
                )
        )
        WorkspaceTheme.fill(
            machineAccentBar,
            color: WorkspaceMachineAccent.tintedBorder(
                accent: machineAccentColor,
                nightAlpha: isHovered ? 1.0 : 0.88,
                dayAlpha: isHovered ? 1.0 : 0.90
            )
        )
    }

    @objc private func stopTapped() { onStop?() }
    @objc private func relaunchTapped() { onRelaunch?() }
    @objc private func closeTapped() { onClose?() }
}
