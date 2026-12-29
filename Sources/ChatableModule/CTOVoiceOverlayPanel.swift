import AppKit
import AppUI

/// Discreet always-on-top overlay of the voice mode, on every Space and above every application:
/// one state icon, and the text being dictated, reviewed or answered.
public final class CTOVoiceOverlayController: NSObject, NSTextViewDelegate {
    public var onSendDraft: ((String) -> Void)?
    public var onCancelDraft: (() -> Void)?
    public var onCancelRecording: (() -> Void)?
    public var onInterruptSpeech: (() -> Void)?
    public var onFocusCTO: (() -> Void)?
    public var onHideOverlay: (() -> Void)?
    public var onDraftEditingChanged: ((Bool) -> Void)?
    /// A draft starts or stops counting down to its automatic sending.
    public var onCountdownChanged: ((Bool) -> Void)?

    public var onPendingDraftChanged: ((Bool) -> Void)?

    public private(set) var hasPendingDraft = false {
        didSet { if oldValue != hasPendingDraft { onPendingDraftChanged?(hasPendingDraft) } }
    }
    /// Only one CTO tab shows its overlay at a time. The others keep theirs ready, with any draft left for review.
    public var isOnStage = true {
        didSet {
            guard oldValue != isOnStage else { return }
            // The user may have moved the overlay while another tab was showing its own.
            if isOnStage { restoreAnchor() }
            relayout()
            syncPanelVisibility()
            sendDraftIfUnseen()
        }
    }
    public private(set) var isUserEditingDraft = false

    let panel: CTOVoiceFloatingPanel
    let icon = CTOVoicePhaseIconView(
        frame: NSRect(x: 0, y: 0, width: CTOVoiceOverlayLayout.iconSize, height: CTOVoiceOverlayLayout.iconSize)
    )
    let goalBadge = CTOVoiceGoalBadgeView(frame: .zero)
    let textArea = CTOVoiceOverlayTextArea(frame: .zero)
    private let backdrop = CTOVoiceOverlayBackdrop(frame: .zero)
    private let countdownTrack = NSView()
    private let countdownLine = NSView()

    private let workersLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let interruptButton = WorkspaceButton(symbol: "speaker.slash", help: "Couper la voix de CTO", symbolSize: 11)
    private let openCTOButton = WorkspaceButton(symbol: "arrow.up.forward.square", help: "Ouvrir l’onglet CTO", symbolSize: 11)
    private let hideButton = WorkspaceButton(symbol: "xmark", help: "Masquer l’overlay flottant", symbolSize: 10)
    let cancelRecordingButton = WorkspaceButton(symbol: "xmark", help: "Annuler l’enregistrement (Échap)", symbolSize: 8.5)
    let cancelDraftButton = WorkspaceButton(symbol: "xmark", help: "Annuler (Échap)", title: "Annuler", symbolSize: 9.5)
    let sendDraftButton = WorkspaceButton(symbol: "arrow.up", help: "Envoyer (↩)", emphasized: true, symbolSize: 11)

    private(set) var content: CTOVoiceOverlayContent = .none
    private var layout = CTOVoiceOverlayLayout()
    private var phase: CTOVoicePhase = .off
    public private(set) var dictationIntent: CTOVoiceDictationIntent = .standard
    private var pendingDraftIntent: CTOVoiceDictationIntent = .standard
    private var transcript = ""
    private var response = ""
    private var isHovered = false

    private let defaults: UserDefaults
    private var anchor = NSPoint.zero
    private var appliedOrigin = NSPoint.zero
    private var isApplyingFrame = false
    private var moveObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    public static let defaultGraceDuration: TimeInterval = 1.2

    private var graceTimer: Timer?
    private var graceDeadline: Date? {
        didSet {
            if (oldValue == nil) != (graceDeadline == nil) { onCountdownChanged?(graceDeadline != nil) }
        }
    }
    private var graceTotalDuration: TimeInterval = defaultGraceDuration

    static let anchorDefaultsKey = "termia.cto.voice.overlayAnchor"
    /// Bottom-left corner of the former 520 pt wide overlay.
    private static let legacyOriginDefaultsKey = "termia.cto.voice.overlayOrigin"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        panel = CTOVoiceFloatingPanel(
            contentRect: NSRect(origin: .zero, size: CTOVoiceOverlayLayout().size),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        configurePanel()
        buildUI()
        restoreAnchor()
        relayout()
    }

    deinit {
        cancelGraceTimer()
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        panel.orderOut(nil)
    }

    /// Asked for by the user, even while another tab has the stage.
    public private(set) var isVisible = false

    public func show() {
        isVisible = true
        relayout()
        syncPanelVisibility()
    }

    public func hide() {
        cancelGraceTimer()
        clearPendingDraftState()
        isHovered = false
        isVisible = false
        syncPanelVisibility()
    }

    private func syncPanelVisibility() {
        if !isVisible || !isOnStage {
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    /// A countdown nobody can see has no purpose: the text goes as it would have.
    private func sendDraftIfUnseen() {
        if !isOnStage, graceDeadline != nil { confirmCurrentDraft() }
    }

    public func update(phase: CTOVoicePhase, isMuted: Bool) {
        self.phase = phase
        if phase == .userSpeaking {
            // Starting a fresh dictation clears any unconfirmed previous draft
            cancelGraceTimer()
            clearPendingDraftState()
        }
        guard phase.isActive else { return hide() }
        relayout()
    }

    public func updateDictationIntent(_ intent: CTOVoiceDictationIntent) {
        guard dictationIntent != intent else { return }
        dictationIntent = intent
        relayout()
    }

    public var showsGoalBadge: Bool {
        !goalBadge.isHidden
    }

    public func updateLevel(_ level: Float) { icon.updateLevel(level) }

    public func updateSpeechLevel(_ level: Float) { icon.updateSpeechLevel(level) }

    public func updateLiveTranscript(_ text: String) {
        guard !hasPendingDraft else { return }
        transcript = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A new request makes the previous reply obsolete.
        if !transcript.isEmpty { response = "" }
        relayout()
    }

    public func presentEditableDraft(
        _ text: String,
        mode: CTOVoiceReviewMode,
        graceDuration: TimeInterval = CTOVoiceOverlayController.defaultGraceDuration,
        intent: CTOVoiceDictationIntent = .standard
    ) {
        cancelGraceTimer()
        // Two sentences dictated in a row before any review: keep both.
        let keepGoal = hasPendingDraft && mode == .manual && pendingDraftIntent == .goal
        let text = hasPendingDraft && mode == .manual ? "\(textArea.text) \(text)" : text
        pendingDraftIntent = keepGoal ? .goal : intent
        hasPendingDraft = true
        isUserEditingDraft = false
        onDraftEditingChanged?(false)
        transcript = ""
        textArea.text = text

        if mode == .autoGrace {
            graceTotalDuration = max(0.15, graceDuration)
            graceDeadline = Date().addingTimeInterval(graceTotalDuration)
            graceTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                self?.tickGraceCountdown()
            }
        }
        relayout()
        textArea.scrollToEnd()
        isVisible = true
        syncPanelVisibility()
        sendDraftIfUnseen()
    }

    public func updateAssistantResponse(_ text: String, isStreaming: Bool) {
        response = KanbanMarkdownRenderer.strippingInternalGoalComments(from: text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        relayout()
    }

    public func updateActiveWorkersCount(_ count: Int) {
        workersLabel.stringValue = count > 0 ? (count == 1 ? "1 agent" : "\(count) agents") : ""
        relayout()
    }

    public func confirmCurrentDraft() {
        guard hasPendingDraft else { return }
        let finalText = textArea.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let intent = pendingDraftIntent
        cancelGraceTimer()
        clearPendingDraftState()
        panel.resignKey()
        guard !finalText.isEmpty else {
            onCancelDraft?()
            return
        }
        onSendDraft?(CTOVoiceEngine.formattedUtterance(finalText, intent: intent))
    }

    public func cancelCurrentDraft() {
        guard hasPendingDraft else { return }
        cancelGraceTimer()
        clearPendingDraftState()
        panel.resignKey()
        onCancelDraft?()
    }

    public func refreshThemeColors() {
        backdrop.refreshTransparency()
        goalBadge.refreshAppearance()
        WorkspaceTheme.fill(countdownTrack, color: WorkspaceTheme.accent.withAlphaComponent(0.18))
        WorkspaceTheme.fill(countdownLine, color: WorkspaceTheme.accent)
    }

    // MARK: - NSTextViewDelegate (keyboard edit, Return and Escape)

    public func textDidChange(_ notification: Notification) {
        pauseGraceForManualEdit()
        relayout()
        textArea.textView.scrollRangeToVisible(textArea.textView.selectedRange())
    }

    public func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)): confirmCurrentDraft()
        case #selector(NSResponder.cancelOperation(_:)): cancelCurrentDraft()
        default: return false
        }
        return true
    }

    // MARK: - Setup

    private func configurePanel() {
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.allowsToolTipsWhenApplicationIsInactive = true
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: panel, queue: .main
        ) { [weak self] _ in
            guard let self, self.panel.isVisible, !self.isApplyingFrame else { return }
            self.adoptDraggedPosition()
            self.defaults.set([Double(self.anchor.x), Double(self.anchor.y)], forKey: Self.anchorDefaultsKey)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.applyFrame()
        }
    }

    private func buildUI() {
        panel.contentView = backdrop
        backdrop.onHoverChanged = { [weak self] hovered in
            self?.isHovered = hovered
            self?.relayout()
        }
        icon.setFrameOrigin(NSPoint(
            x: CTOVoiceOverlayLayout.padding, y: (CTOVoiceOverlayLayout().size.height - CTOVoiceOverlayLayout.iconSize) / 2
        ))
        backdrop.addSubview(icon)

        goalBadge.isHidden = true
        goalBadge.setAccessibilityIdentifier("chatable.voice.overlay.goalBadge")
        backdrop.addSubview(goalBadge)

        textArea.textView.delegate = self
        textArea.textView.setAccessibilityLabel("Transcription vocale")
        textArea.textView.onClickToEdit = { [weak self] in self?.beginKeyboardEdit() }
        backdrop.addSubview(textArea)

        countdownTrack.wantsLayer = true
        countdownTrack.layer?.cornerRadius = 1
        countdownTrack.isHidden = true
        backdrop.addSubview(countdownTrack)

        countdownLine.wantsLayer = true
        countdownLine.layer?.cornerRadius = 1
        countdownLine.isHidden = true
        backdrop.addSubview(countdownLine)

        cancelRecordingButton.setAccessibilityIdentifier("chatable.voice.overlay.cancelRecording")
        cancelDraftButton.font = WorkspaceTheme.ui(11, weight: .medium)
        cancelDraftButton.setAccessibilityIdentifier("chatable.voice.overlay.cancelDraft")
        sendDraftButton.setAccessibilityIdentifier("chatable.voice.overlay.sendDraft")

        let actions: [(WorkspaceButton, Selector)] = [
            (interruptButton, #selector(interruptTapped)), (openCTOButton, #selector(openCTOTapped)),
            (hideButton, #selector(hideTapped)), (cancelRecordingButton, #selector(cancelRecordingTapped)),
            (cancelDraftButton, #selector(cancelDraftTapped)), (sendDraftButton, #selector(sendDraftTapped)),
        ]
        for (button, action) in actions {
            button.acceptsClickWhenInactive = true
            button.target = self
            button.action = action
            backdrop.addSubview(button)
        }
        backdrop.addSubview(workersLabel)
        refreshThemeColors()
    }

    // MARK: - Layout

    private func relayout() {
        let previous = content
        content = .resolve(phase: phase, hasDraft: hasPendingDraft, transcript: transcript, response: response)
        icon.update(phase: phase, isReviewing: hasPendingDraft)

        var followsEnd = true
        switch content {
        case .none: textArea.text = ""
        case .draft: followsEnd = false
        case .transcript(let text), .status(let text): textArea.text = text
        case .response(let text):
            // Leave the reader where they scrolled in a long reply.
            if case .response = previous { followsEnd = textArea.isAtEnd }
            textArea.text = text
        }
        let isResponse: Bool
        if case .response = content { isResponse = true } else { isResponse = false }
        textArea.textView.isEditable = hasPendingDraft
        textArea.textView.isSelectable = hasPendingDraft || isResponse
        textArea.isHidden = content == .none

        adoptDraggedPosition()
        let showGoalBadge: Bool
        if hasPendingDraft {
            showGoalBadge = pendingDraftIntent == .goal
        } else {
            switch phase {
            case .userSpeaking, .dictationLocked, .transcribing:
                showGoalBadge = dictationIntent == .goal
            default:
                showGoalBadge = false
            }
        }
        goalBadge.isHidden = !showGoalBadge
        let badgeSize = showGoalBadge ? goalBadge.fittingSize : .zero
        layout.badgeWidth = showGoalBadge ? ceil(badgeSize.width) : 0
        layout.textHeight = content == .none ? 0 : CTOVoiceOverlayLayout.visibleTextHeight(
            fullHeight: textArea.fullTextHeight, maximumLines: content.maximumLines
        )
        layout.controlsWidth = placeControls(startingAt: layout.baseWidth)
        applyFrame()

        if showGoalBadge {
            let rowHeight = CTOVoiceOverlayLayout().size.height
            goalBadge.frame = NSRect(
                x: layout.badgeX,
                y: (rowHeight - badgeSize.height) / 2,
                width: badgeSize.width,
                height: badgeSize.height
            )
        }
        textArea.frame = NSRect(
            x: layout.textOriginX, y: CTOVoiceOverlayLayout.padding,
            width: CTOVoiceOverlayLayout.textWidth, height: layout.textHeight
        )
        if followsEnd { textArea.scrollToEnd() }
        textArea.updateFade(enabled: !textArea.textView.isSelectable)
        updateCountdown()
    }

    /// Buttons only appear on hover, except those the current state calls for. Returns the width they need.
    private func placeControls(startingAt start: CGFloat) -> CGFloat {
        let isRecordingPhase = phase == .userSpeaking || phase == .dictationLocked
        let shown: [NSView]
        if hasPendingDraft {
            shown = [cancelDraftButton, sendDraftButton]
        } else if isRecordingPhase {
            shown = (isHovered && !workersLabel.stringValue.isEmpty ? [workersLabel] : [])
                + (isHovered ? [openCTOButton] : [])
                + [cancelRecordingButton]
        } else {
            shown = (isHovered && !workersLabel.stringValue.isEmpty ? [workersLabel] : [])
                + (phase == .assistantSpeaking ? [interruptButton] : [])
                + (isHovered ? [openCTOButton, hideButton] : [])
        }
        for view in [workersLabel, interruptButton, openCTOButton, hideButton, cancelRecordingButton, cancelDraftButton, sendDraftButton] {
            view.isHidden = !shown.contains(view)
        }
        guard !shown.isEmpty else { return 0 }
        let rowHeight = CTOVoiceOverlayLayout().size.height
        var x = start
        for view in shown {
            let size: NSSize
            if view === workersLabel {
                size = view.fittingSize
            } else if view === cancelDraftButton {
                size = NSSize(width: ceil(cancelDraftButton.intrinsicContentSize.width) + 2, height: 22)
            } else if view === cancelRecordingButton {
                size = NSSize(width: 18, height: 18)
            } else {
                size = NSSize(width: 24, height: 22)
            }
            view.frame = NSRect(x: x, y: (rowHeight - size.height) / 2, width: size.width, height: size.height)
            x += size.width + (view === cancelRecordingButton ? 2 : 4)
        }
        return x - start + 2
    }

    private var screenFrame: NSRect {
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main ?? NSScreen.screens.first
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func applyFrame() {
        let frame = layout.frame(anchor: anchor, in: screenFrame)
        if frame != panel.frame {
            isApplyingFrame = true
            panel.setFrame(frame, display: true)
            isApplyingFrame = false
        }
        appliedOrigin = panel.frame.origin
    }

    /// The user may drag the panel while it is being updated: follow the panel, do not pull it back.
    private func adoptDraggedPosition() {
        guard panel.isVisible, panel.frame.origin != appliedOrigin else { return }
        let screen = panel.screen?.visibleFrame ?? screenFrame
        anchor = layout.anchor(for: panel.frame, in: screen)
        appliedOrigin = panel.frame.origin
    }

    private func restoreAnchor() {
        if let saved = defaults.array(forKey: Self.anchorDefaultsKey) as? [Double], saved.count == 2 {
            anchor = NSPoint(x: saved[0], y: saved[1])
        } else if let old = defaults.array(forKey: Self.legacyOriginDefaultsKey) as? [Double], old.count == 2 {
            anchor = NSPoint(x: old[0] + 260, y: old[1])
        } else {
            let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? screenFrame
            anchor = NSPoint(x: screen.midX, y: screen.minY + 28)
        }
    }

    var savedAnchor: NSPoint { anchor }

    // MARK: - Draft review

    private func beginKeyboardEdit() {
        guard hasPendingDraft else { return }
        pauseGraceForManualEdit()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textArea.textView)
    }

    private func pauseGraceForManualEdit() {
        guard hasPendingDraft, !isUserEditingDraft else { return }
        isUserEditingDraft = true
        cancelGraceTimer()
        updateCountdown()
        onDraftEditingChanged?(true)
    }

    private func tickGraceCountdown() {
        guard hasPendingDraft, !isUserEditingDraft, let deadline = graceDeadline else {
            cancelGraceTimer()
            return
        }
        if deadline.timeIntervalSinceNow <= 0 {
            confirmCurrentDraft()
        } else {
            updateCountdown()
        }
    }

    /// Thin line under the text, shrinking until the draft is sent.
    private func updateCountdown() {
        guard hasPendingDraft, let deadline = graceDeadline else {
            countdownTrack.isHidden = true
            countdownLine.isHidden = true
            return
        }
        let fraction = max(0, min(1, deadline.timeIntervalSinceNow / graceTotalDuration))
        let y = layout.size.height - 4
        countdownTrack.isHidden = false
        countdownTrack.frame = NSRect(
            x: layout.textOriginX, y: y,
            width: CTOVoiceOverlayLayout.textWidth, height: 2
        )
        countdownLine.isHidden = false
        countdownLine.frame = NSRect(
            x: layout.textOriginX, y: y,
            width: CTOVoiceOverlayLayout.textWidth * CGFloat(fraction), height: 2
        )
    }

    private func cancelGraceTimer() {
        graceTimer?.invalidate()
        graceTimer = nil
        graceDeadline = nil
    }

    private func clearPendingDraftState() {
        hasPendingDraft = false
        pendingDraftIntent = .standard
        isUserEditingDraft = false
        transcript = ""
        onDraftEditingChanged?(false)
        if panel.firstResponder === textArea.textView { panel.makeFirstResponder(nil) }
        relayout()
    }

    @objc private func sendDraftTapped() { confirmCurrentDraft() }
    @objc private func cancelDraftTapped() { cancelCurrentDraft() }
    @objc private func cancelRecordingTapped() { onCancelRecording?() }
    @objc private func interruptTapped() { onInterruptSpeech?() }
    @objc private func openCTOTapped() { onFocusCTO?() }
    @objc private func hideTapped() {
        hide()
        onHideOverlay?()
    }
}
