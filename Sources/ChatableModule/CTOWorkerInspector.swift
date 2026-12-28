import AgentsCore
import AppKit
import AppUI

/// Everything a worker was asked and answered, live, with what can be done next.
final class CTOWorkerInspectorController: NSViewController {
    static let size = NSSize(width: 520, height: 440)

    var onStop: ((UUID) -> Void)?
    var onOpenInChatable: ((CTOWorkerRecord) -> Void)?
    var onOpenInTerminal: ((CTOWorkerRecord) -> Void)?
    var onRemove: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    /// The follow-up is empty when the user just wants the task carried on.
    var onRelaunch: ((UUID, String) -> Void)?

    private(set) var worker: CTOWorkerRecord
    let proofStrip = CTOWorkerProofStripView(thumbnailSize: NSSize(width: 132, height: 84), maxCharsPerLinkRow: 58)

    private let dotView = NSView()
    private let titleLabel = WorkspaceTheme.label("", size: 13.5, color: WorkspaceTheme.text, weight: .semibold)
    private let metaLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .regular)
    let stopButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter l’agent", symbolSize: 10.5)
    private let openChatableButton = WorkspaceButton(symbol: "bubble.left.and.bubble.right", help: "Ouvrir dans un onglet Chatable", symbolSize: 12)
    private let openTerminalButton = WorkspaceButton(symbol: "terminal", help: "Reprendre dans un terminal", symbolSize: 12)
    let closeButton = WorkspaceButton("Clôturer")
    let removeButton = WorkspaceButton(symbol: "trash", help: "Supprimer définitivement", symbolSize: 11.5)
    let followUpField = NSTextField()
    let relaunchButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Relancer l’agent dans la même conversation", title: "Relancer", symbolSize: 11)
    private let footer = NSStackView()
    private let scrollView = NSScrollView()
    private let documentView = ChatFlippedDocumentView()
    private let turnsStack = NSStackView()

    init(worker: CTOWorkerRecord) {
        self.worker = worker
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: Self.size))
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        view = root

        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4

        titleLabel.lineBreakMode = .byTruncatingTail
        metaLabel.lineBreakMode = .byTruncatingTail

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
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        relaunchButton.target = self
        relaunchButton.action = #selector(relaunchTapped)
        followUpField.target = self
        followUpField.action = #selector(relaunchTapped)
        followUpField.cell?.sendsActionOnEndEditing = false
        followUpField.placeholderString = "Demander une suite…"
        followUpField.setAccessibilityLabel("Suite à donner")
        followUpField.font = WorkspaceTheme.ui(12.5)
        followUpField.isBordered = false
        followUpField.drawsBackground = false
        followUpField.focusRingType = .none
        followUpField.lineBreakMode = .byTruncatingTail
        followUpField.cell?.isScrollable = true

        let footerDivider = NSView()
        WorkspaceTheme.fill(footerDivider, color: WorkspaceTheme.border)
        let composer = NSStackView(views: [followUpField, relaunchButton])
        composer.orientation = .horizontal
        composer.alignment = .centerY
        composer.spacing = 10
        composer.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 10)
        footer.orientation = .vertical
        footer.alignment = .leading
        footer.spacing = 0
        for part in [footerDivider, composer] {
            footer.addArrangedSubview(part)
            part.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true
        }

        let actions = NSStackView(views: [closeButton, stopButton, openChatableButton, openTerminalButton, removeButton])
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
        let body = NSStackView(views: [scrollView, footer])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 0
        body.detachesHiddenViews = true
        body.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(body)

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

            body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.topAnchor.constraint(equalTo: divider.bottomAnchor),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scrollView.widthAnchor.constraint(equalTo: body.widthAnchor),
            footer.widthAnchor.constraint(equalTo: body.widthAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),
            composer.heightAnchor.constraint(equalToConstant: 44),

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
        WorkspaceTheme.fill(dotView, color: worker.statusColor)

        titleLabel.stringValue = worker.name
        metaLabel.stringValue = ([worker.statusTitle] + worker.metaParts).joined(separator: " · ")

        stopButton.isHidden = worker.status != .running
        removeButton.isHidden = worker.status == .running
        closeButton.isHidden = worker.lifecycle != .attention
        footer.isHidden = worker.status == .running

        for sub in turnsStack.arrangedSubviews {
            turnsStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        proofStrip.onOpenURL = { [weak self] url in self?.openURL(url) }
        proofStrip.update(links: worker.testLinks, screenshots: worker.screenshots)
        if !proofStrip.isHidden {
            turnsStack.addArrangedSubview(proofStrip)
            proofStrip.widthAnchor.constraint(equalTo: turnsStack.widthAnchor).isActive = true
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
                md.onOpenURL = { [weak self] url in self?.openURL(url) }
                md.setMarkdown(responseTrimmed)
                turnsStack.addArrangedSubview(md)
                md.widthAnchor.constraint(equalTo: turnsStack.widthAnchor).isActive = true
            } else if worker.status == .running && turn.id == worker.turns.last?.id {
                let waiting = WorkspaceTheme.label(worker.liveActivity ?? "En cours…", size: 11.5, color: WorkspaceTheme.muted, weight: .regular)
                turnsStack.addArrangedSubview(waiting)
            }

            // An interruption is known to the worker, not to the turn it cut short.
            if let err = turn.error ?? (turn.id == worker.turns.last?.id ? worker.lastError : nil), !err.isEmpty {
                let errLabel = WorkspaceTheme.label(err, size: 11.5, color: WorkspaceTheme.attention, weight: .medium)
                errLabel.maximumNumberOfLines = 0
                errLabel.lineBreakMode = .byWordWrapping
                errLabel.isSelectable = true
                turnsStack.addArrangedSubview(errLabel)
                errLabel.widthAnchor.constraint(equalTo: turnsStack.widthAnchor).isActive = true
            }
        }
    }

    private func openURL(_ url: URL) {
        if let onOpenURL {
            onOpenURL(url)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func stopTapped() { onStop?(worker.id) }
    @objc private func openChatableTapped() { onOpenInChatable?(worker) }
    @objc private func openTerminalTapped() { onOpenInTerminal?(worker) }
    @objc private func removeTapped() { onRemove?(worker.id) }
    @objc private func closeTapped() { onClose?(worker.id) }
    @objc private func relaunchTapped() { onRelaunch?(worker.id, followUpField.stringValue) }
}
