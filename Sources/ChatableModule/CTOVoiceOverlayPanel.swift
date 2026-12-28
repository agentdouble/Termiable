import AppKit
import AppUI

// MARK: - Non-Activating Always-On-Top Floating Panel

private final class CTOVoiceFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class CTOOverlayDraftField: NSTextField {
    var onFocusForEdit: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onFocusForEdit?()
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        onFocusForEdit?()
        return super.becomeFirstResponder()
    }
}

/// Always-on-top floating HUD overlay showing live voice transcription (editable before send)
/// and CTO's live response across every macOS Space and application window.
public final class CTOVoiceOverlayController: NSObject, NSTextFieldDelegate {
    public var onSendDraft: ((String) -> Void)?
    public var onCancelDraft: (() -> Void)?
    public var onInterruptSpeech: (() -> Void)?
    public var onFocusCTO: (() -> Void)?
    public var onHideOverlay: (() -> Void)?
    public var onDraftEditingChanged: ((Bool) -> Void)?

    public private(set) var hasPendingDraft = false
    public private(set) var isUserEditingDraft = false

    private let panel: CTOVoiceFloatingPanel
    private let card = NSView()
    private let levelMeter = CTOVoiceLevelMeterView()
    private let phaseLabel = WorkspaceTheme.label("Mode vocal CTO", size: 12, color: WorkspaceTheme.text, weight: .semibold)
    private let workersBadge = WorkspaceTheme.label("", size: 10.5, color: WorkspaceTheme.accent, weight: .medium)
    private let interruptButton = WorkspaceButton(symbol: "speaker.slash", help: "Couper la voix de CTO", symbolSize: 11)
    private let openCTOButton = WorkspaceButton(symbol: "arrow.up.forward.square", help: "Ouvrir l’onglet CTO", symbolSize: 11.5)
    private let hideButton = WorkspaceButton(symbol: "xmark", help: "Masquer l’overlay flottant", symbolSize: 10)

    private let draftContainer = NSView()
    private let draftField = CTOOverlayDraftField()
    private let draftHintLabel = WorkspaceTheme.label("", size: 10.5, color: WorkspaceTheme.muted, weight: .regular)
    private let countdownTrack = NSView()
    private let countdownFill = NSView()
    private var countdownWidthConstraint: NSLayoutConstraint?
    private let cancelDraftButton = WorkspaceButton("Annuler", emphasized: false)
    private let sendDraftButton = WorkspaceButton("Envoyer", emphasized: true)
    private let draftActionsRow = NSStackView()

    private let responseDivider = NSView()
    private let responseContainer = NSView()
    private let responseHeader = WorkspaceTheme.label("CTO", size: 10, color: WorkspaceTheme.muted, weight: .semibold)
    private let responseScroll = NSScrollView()
    private let responseTextView = NSTextView()

    private let mainStack = NSStackView()
    private var currentPhase: CTOVoicePhase = .off
    private var graceTimer: Timer?
    private var graceDeadline: Date?
    private var graceTotalDuration: TimeInterval = 2.5
    private var panelWidth: CGFloat = 520

    private static let originDefaultsKey = "termia.cto.voice.overlayOrigin"

    public override init() {
        let initialRect = NSRect(x: 0, y: 0, width: 520, height: 84)
        panel = CTOVoiceFloatingPanel(
            contentRect: initialRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        configurePanel()
        buildUI()
        positionInitialFrame()
    }

    deinit {
        cancelGraceTimer()
        panel.orderOut(nil)
    }

    public var isVisible: Bool { panel.isVisible }

    public func show() {
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        relayoutHeight()
    }

    public func hide() {
        cancelGraceTimer()
        clearPendingDraftState()
        panel.orderOut(nil)
    }

    public func update(phase: CTOVoicePhase, isMuted: Bool) {
        currentPhase = phase
        if !hasPendingDraft {
            phaseLabel.stringValue = phase.displayLabel
        }
        switch phase {
        case .error:
            phaseLabel.textColor = WorkspaceTheme.attention
        case .userSpeaking, .dictationLocked, .assistantSpeaking:
            phaseLabel.textColor = WorkspaceTheme.accent
        default:
            phaseLabel.textColor = WorkspaceTheme.text
        }
        interruptButton.isHidden = phase != .assistantSpeaking
        if phase == .userSpeaking {
            // Starting a fresh dictation clears any unconfirmed previous draft
            cancelGraceTimer()
            clearPendingDraftState()
        }
        if !phase.isActive {
            hide()
            return
        }
        updateLevel(0)
        relayoutHeight()
    }

    public func updateLevel(_ level: Float) {
        let color: NSColor
        switch currentPhase {
        case .userSpeaking, .dictationLocked: color = WorkspaceTheme.accent
        case .assistantSpeaking: color = NSColor.systemGreen
        case .muted, .error: color = WorkspaceTheme.muted
        default: color = WorkspaceTheme.muted.withAlphaComponent(0.75)
        }
        levelMeter.update(level: level, activeColor: color)
    }

    public func updateLiveTranscript(_ text: String) {
        guard !hasPendingDraft else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            draftContainer.isHidden = true
            draftField.stringValue = ""
        } else {
            draftContainer.isHidden = false
            draftField.isEditable = false
            draftField.isSelectable = false
            draftField.stringValue = trimmed
            draftActionsRow.isHidden = true
            countdownTrack.isHidden = true
        }
        relayoutHeight()
    }

    public func presentEditableDraft(_ text: String, mode: CTOVoiceReviewMode, graceDuration: TimeInterval = 2.5) {
        cancelGraceTimer()
        // Two sentences dictated in a row before any review: keep both.
        let text = hasPendingDraft && mode == .manual ? "\(draftField.stringValue) \(text)" : text
        hasPendingDraft = true
        isUserEditingDraft = false
        onDraftEditingChanged?(false)

        draftContainer.isHidden = false
        draftField.isEditable = true
        draftField.isSelectable = true
        draftField.stringValue = text
        draftActionsRow.isHidden = false

        if mode == .autoGrace {
            graceTotalDuration = max(0.8, graceDuration)
            graceDeadline = Date().addingTimeInterval(graceTotalDuration)
            countdownTrack.isHidden = false
            updateCountdownVisual(fraction: 1.0)
            phaseLabel.stringValue = "Cliquer pour corriger · envoi auto"
            draftHintLabel.stringValue = "Modifie au clavier si besoin, puis ↩"
            graceTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                self?.tickGraceCountdown()
            }
        } else {
            countdownTrack.isHidden = true
            phaseLabel.stringValue = "Relis ou modifie avant envoi"
            draftHintLabel.stringValue = "↩ Envoyer · Échap Annuler"
        }
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        relayoutHeight()
    }

    public func updateAssistantResponse(_ text: String, isStreaming: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            responseDivider.isHidden = true
            responseContainer.isHidden = true
            responseTextView.string = ""
        } else {
            responseDivider.isHidden = false
            responseContainer.isHidden = false
            responseHeader.stringValue = isStreaming ? "CTO · RÉPONSE EN COURS" : "CTO"
            if responseTextView.string != trimmed {
                responseTextView.string = trimmed
                responseTextView.scrollToEndOfDocument(nil)
            }
        }
        relayoutHeight()
    }

    public func updateActiveWorkersCount(_ count: Int) {
        if count > 0 {
            workersBadge.stringValue = count == 1 ? "1 agent actif" : "\(count) agents actifs"
            workersBadge.isHidden = false
        } else {
            workersBadge.stringValue = ""
            workersBadge.isHidden = true
        }
    }

    public func confirmCurrentDraft() {
        guard hasPendingDraft else { return }
        let finalText = draftField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        cancelGraceTimer()
        clearPendingDraftState()
        panel.resignKey()
        guard !finalText.isEmpty else {
            onCancelDraft?()
            return
        }
        onSendDraft?(finalText)
    }

    public func cancelCurrentDraft() {
        guard hasPendingDraft else { return }
        cancelGraceTimer()
        clearPendingDraftState()
        panel.resignKey()
        onCancelDraft?()
    }

    public func refreshThemeColors() {
        WorkspaceTheme.fill(card, color: WorkspaceTheme.canvas.withAlphaComponent(0.96))
        WorkspaceTheme.setBorder(card, color: WorkspaceTheme.border)
        WorkspaceTheme.fill(draftContainer, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(draftContainer, color: WorkspaceTheme.accent.withAlphaComponent(0.35))
        WorkspaceTheme.fill(responseDivider, color: WorkspaceTheme.border)
        WorkspaceTheme.fill(countdownTrack, color: WorkspaceTheme.border)
        WorkspaceTheme.fill(countdownFill, color: WorkspaceTheme.accent)
        draftField.textColor = WorkspaceTheme.text
        responseTextView.textColor = WorkspaceTheme.text
    }

    // MARK: - NSTextFieldDelegate (Keyboard Edit & Return/Escape)

    public func controlTextDidBeginEditing(_ obj: Notification) {
        pauseGraceForManualEdit()
    }

    public func controlTextDidChange(_ obj: Notification) {
        pauseGraceForManualEdit()
        relayoutHeight()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            confirmCurrentDraft()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelCurrentDraft()
            return true
        }
        return false
    }

    // MARK: - Private Setup & Layout

    private func configurePanel() {
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.panel.isVisible else { return }
            let origin = self.panel.frame.origin
            UserDefaults.standard.set([Double(origin.x), Double(origin.y)], forKey: Self.originDefaultsKey)
        }
    }

    private func buildUI() {
        let content = NSView()
        content.wantsLayer = true
        panel.contentView = content

        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        card.layer?.masksToBounds = true
        content.addSubview(card)

        phaseLabel.lineBreakMode = .byTruncatingTail
        phaseLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        workersBadge.isHidden = true
        workersBadge.setContentHuggingPriority(.required, for: .horizontal)

        interruptButton.target = self
        interruptButton.action = #selector(interruptTapped)
        interruptButton.isHidden = true

        openCTOButton.target = self
        openCTOButton.action = #selector(openCTOTapped)

        hideButton.target = self
        hideButton.action = #selector(hideTapped)

        let leftHeader = NSStackView(views: [levelMeter, phaseLabel, workersBadge])
        leftHeader.orientation = .horizontal
        leftHeader.alignment = .centerY
        leftHeader.spacing = 8
        leftHeader.detachesHiddenViews = true

        let rightHeader = NSStackView(views: [interruptButton, openCTOButton, hideButton])
        rightHeader.orientation = .horizontal
        rightHeader.alignment = .centerY
        rightHeader.spacing = 4
        rightHeader.detachesHiddenViews = true

        let headerRow = NSStackView(views: [leftHeader, NSView(), rightHeader])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        // Editable draft / live transcript box
        draftContainer.translatesAutoresizingMaskIntoConstraints = false
        draftContainer.wantsLayer = true
        draftContainer.layer?.cornerRadius = 9
        draftContainer.layer?.borderWidth = 1
        draftContainer.isHidden = true

        draftField.isBordered = false
        draftField.drawsBackground = false
        draftField.focusRingType = .none
        draftField.font = WorkspaceTheme.ui(13)
        draftField.textColor = WorkspaceTheme.text
        draftField.usesSingleLineMode = false
        draftField.lineBreakMode = .byWordWrapping
        draftField.maximumNumberOfLines = 4
        draftField.placeholderString = "Transcription vocale…"
        draftField.delegate = self
        draftField.onFocusForEdit = { [weak self] in
            guard let self, self.hasPendingDraft else { return }
            self.pauseGraceForManualEdit()
            NSApp.activate(ignoringOtherApps: true)
            self.panel.makeKeyAndOrderFront(nil)
            self.panel.makeFirstResponder(self.draftField)
        }
        draftField.translatesAutoresizingMaskIntoConstraints = false

        countdownTrack.translatesAutoresizingMaskIntoConstraints = false
        countdownTrack.wantsLayer = true
        countdownTrack.layer?.cornerRadius = 1.5
        countdownTrack.isHidden = true
        countdownFill.translatesAutoresizingMaskIntoConstraints = false
        countdownFill.wantsLayer = true
        countdownFill.layer?.cornerRadius = 1.5
        countdownTrack.addSubview(countdownFill)
        let fillW = countdownFill.widthAnchor.constraint(equalToConstant: 0)
        countdownWidthConstraint = fillW
        NSLayoutConstraint.activate([
            countdownTrack.heightAnchor.constraint(equalToConstant: 3),
            countdownFill.leadingAnchor.constraint(equalTo: countdownTrack.leadingAnchor),
            countdownFill.topAnchor.constraint(equalTo: countdownTrack.topAnchor),
            countdownFill.bottomAnchor.constraint(equalTo: countdownTrack.bottomAnchor),
            fillW,
        ])

        cancelDraftButton.target = self
        cancelDraftButton.action = #selector(cancelDraftTapped)
        sendDraftButton.target = self
        sendDraftButton.action = #selector(sendDraftTapped)

        draftActionsRow.orientation = .horizontal
        draftActionsRow.alignment = .centerY
        draftActionsRow.spacing = 6
        draftActionsRow.addArrangedSubview(draftHintLabel)
        draftActionsRow.addArrangedSubview(NSView())
        draftActionsRow.addArrangedSubview(cancelDraftButton)
        draftActionsRow.addArrangedSubview(sendDraftButton)
        draftActionsRow.isHidden = true

        let draftStack = NSStackView(views: [draftField, countdownTrack, draftActionsRow])
        draftStack.orientation = .vertical
        draftStack.alignment = .leading
        draftStack.spacing = 6
        draftStack.detachesHiddenViews = true
        draftStack.translatesAutoresizingMaskIntoConstraints = false
        draftContainer.addSubview(draftStack)
        NSLayoutConstraint.activate([
            draftStack.leadingAnchor.constraint(equalTo: draftContainer.leadingAnchor, constant: 10),
            draftStack.trailingAnchor.constraint(equalTo: draftContainer.trailingAnchor, constant: -10),
            draftStack.topAnchor.constraint(equalTo: draftContainer.topAnchor, constant: 8),
            draftStack.bottomAnchor.constraint(equalTo: draftContainer.bottomAnchor, constant: -8),
            draftField.widthAnchor.constraint(equalTo: draftStack.widthAnchor),
            countdownTrack.widthAnchor.constraint(equalTo: draftStack.widthAnchor),
            draftActionsRow.widthAnchor.constraint(equalTo: draftStack.widthAnchor),
        ])

        // CTO live response view
        responseDivider.translatesAutoresizingMaskIntoConstraints = false
        responseDivider.isHidden = true

        responseContainer.translatesAutoresizingMaskIntoConstraints = false
        responseContainer.isHidden = true

        responseTextView.isEditable = false
        responseTextView.isSelectable = true
        responseTextView.drawsBackground = false
        responseTextView.font = WorkspaceTheme.ui(12.5)
        responseTextView.textColor = WorkspaceTheme.text
        responseTextView.textContainerInset = NSSize(width: 0, height: 2)
        responseTextView.textContainer?.lineFragmentPadding = 0
        responseTextView.isHorizontallyResizable = false
        responseTextView.isVerticallyResizable = true
        responseTextView.autoresizingMask = [.width]

        responseScroll.drawsBackground = false
        responseScroll.borderType = .noBorder
        responseScroll.hasVerticalScroller = true
        responseScroll.hasHorizontalScroller = false
        responseScroll.autohidesScrollers = true
        responseScroll.documentView = responseTextView
        responseScroll.translatesAutoresizingMaskIntoConstraints = false

        let respStack = NSStackView(views: [responseHeader, responseScroll])
        respStack.orientation = .vertical
        respStack.alignment = .leading
        respStack.spacing = 4
        respStack.translatesAutoresizingMaskIntoConstraints = false
        responseContainer.addSubview(respStack)
        NSLayoutConstraint.activate([
            respStack.leadingAnchor.constraint(equalTo: responseContainer.leadingAnchor),
            respStack.trailingAnchor.constraint(equalTo: responseContainer.trailingAnchor),
            respStack.topAnchor.constraint(equalTo: responseContainer.topAnchor),
            respStack.bottomAnchor.constraint(equalTo: responseContainer.bottomAnchor),
            responseScroll.widthAnchor.constraint(equalTo: respStack.widthAnchor),
            responseScroll.heightAnchor.constraint(equalToConstant: 86),
        ])

        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 8
        mainStack.detachesHiddenViews = true
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.addArrangedSubview(headerRow)
        mainStack.addArrangedSubview(draftContainer)
        mainStack.addArrangedSubview(responseDivider)
        mainStack.addArrangedSubview(responseContainer)
        card.addSubview(mainStack)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            card.topAnchor.constraint(equalTo: content.topAnchor),
            card.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            mainStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            mainStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            mainStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            mainStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),

            headerRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            draftContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            responseDivider.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            responseDivider.heightAnchor.constraint(equalToConstant: 1),
            responseContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor),

            interruptButton.widthAnchor.constraint(equalToConstant: 24),
            interruptButton.heightAnchor.constraint(equalToConstant: 24),
            openCTOButton.widthAnchor.constraint(equalToConstant: 24),
            openCTOButton.heightAnchor.constraint(equalToConstant: 24),
            hideButton.widthAnchor.constraint(equalToConstant: 22),
            hideButton.heightAnchor.constraint(equalToConstant: 22),
        ])

        refreshThemeColors()
    }

    private func positionInitialFrame() {
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let saved = UserDefaults.standard.array(forKey: Self.originDefaultsKey) as? [Double],
           saved.count == 2 {
            let x = max(screenFrame.minX + 12, min(screenFrame.maxX - panelWidth - 12, CGFloat(saved[0])))
            let y = max(screenFrame.minY + 12, min(screenFrame.maxY - 120, CGFloat(saved[1])))
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            let x = screenFrame.midX - panelWidth / 2
            let y = screenFrame.minY + 28
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }

    private func relayoutHeight() {
        guard let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize.height
        let targetHeight = max(46, min(320, ceil(fitting)))
        var frame = panel.frame
        if abs(frame.height - targetHeight) > 1 || abs(frame.width - panelWidth) > 1 {
            frame.size = NSSize(width: panelWidth, height: targetHeight)
            panel.setFrame(frame, display: true)
        }
    }

    private func pauseGraceForManualEdit() {
        guard hasPendingDraft, !isUserEditingDraft else { return }
        isUserEditingDraft = true
        cancelGraceTimer()
        countdownTrack.isHidden = true
        phaseLabel.stringValue = "Édition au clavier — ↩ pour envoyer"
        draftHintLabel.stringValue = "↩ Envoyer · Échap Annuler"
        onDraftEditingChanged?(true)
        relayoutHeight()
    }

    private func tickGraceCountdown() {
        guard hasPendingDraft, !isUserEditingDraft, let deadline = graceDeadline else {
            cancelGraceTimer()
            return
        }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 {
            confirmCurrentDraft()
            return
        }
        let fraction = max(0, min(1, remaining / graceTotalDuration))
        updateCountdownVisual(fraction: fraction)
        let sec = Int(ceil(remaining))
        phaseLabel.stringValue = "Envoi dans \(sec) s · cliquer pour corriger"
    }

    private func updateCountdownVisual(fraction: Double) {
        let trackWidth = max(1, countdownTrack.bounds.width > 0 ? countdownTrack.bounds.width : (panelWidth - 48))
        countdownWidthConstraint?.constant = trackWidth * CGFloat(fraction)
    }

    private func cancelGraceTimer() {
        graceTimer?.invalidate()
        graceTimer = nil
        graceDeadline = nil
    }

    private func clearPendingDraftState() {
        hasPendingDraft = false
        isUserEditingDraft = false
        onDraftEditingChanged?(false)
        draftContainer.isHidden = true
        draftActionsRow.isHidden = true
        countdownTrack.isHidden = true
        draftField.stringValue = ""
        draftField.isEditable = false
        phaseLabel.stringValue = currentPhase.displayLabel
        relayoutHeight()
    }

    @objc private func sendDraftTapped() { confirmCurrentDraft() }
    @objc private func cancelDraftTapped() { cancelCurrentDraft() }
    @objc private func interruptTapped() { onInterruptSpeech?() }
    @objc private func openCTOTapped() { onFocusCTO?() }
    @objc private func hideTapped() {
        hide()
        onHideOverlay?()
    }
}
