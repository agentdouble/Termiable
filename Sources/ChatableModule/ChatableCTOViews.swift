import AgentsCore
import AppKit
import AppUI
import RemoteSSH

// MARK: - Worker in the conversation

/// A worker launched by CTO, as an entry of the conversation: its mark, its name, what it is doing or what it did.
/// Its height is the same during the whole run, whatever the activity says.
final class CTOWorkerCardRowView: NSView {
    var onInspect: ((CTOWorkerRecord, NSView) -> Void)?
    var onStop: ((UUID) -> Void)?
    var onOpenInChatable: ((CTOWorkerRecord) -> Void)?
    var onOpenInTerminal: ((CTOWorkerRecord) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    private(set) var worker: CTOWorkerRecord
    private(set) var machineAccentColor: NSColor
    private static let leadingInset: CGFloat = 14
    private static let textLeadingInset: CGFloat = 38
    private static let trailingInset: CGFloat = 14
    private static let verticalInset: CGFloat = 10
    let cardSurface = NSView()
    private let machineAccentBar = NSView()
    private let sign = ActivitySignView()
    private let doneMark = NSImageView()
    private let titleLabel = WorkspaceTheme.label("", size: 13.5, weight: .semibold)
    let metaLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted)
    private let stopButton = WorkspaceButton(symbol: "stop.fill", help: "Arrêter l’agent", symbolSize: 9.5)
    private let openChatableButton = WorkspaceButton(symbol: "bubble.left.and.bubble.right", help: "Ouvrir dans un onglet Chatable", symbolSize: 11)
    private let openTerminalButton = WorkspaceButton(symbol: "terminal", help: "Reprendre dans un terminal", symbolSize: 11)
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    /// Why the worker runs with something else than what was asked for.
    let noticeLabel = NSTextField(wrappingLabelWithString: "")
    let proofStrip = CTOWorkerProofStripView(thumbnailSize: NSSize(width: 120, height: 76), maxCharsPerLinkRow: 56)
    private var isHovered = false { didSet { refreshHover() } }
    private var tracking: NSTrackingArea?

    init(worker: CTOWorkerRecord, machineColor: NSColor? = nil) {
        self.worker = worker
        self.machineAccentColor = machineColor ?? WorkspaceMachineAccent.color(
            forConnectionID: worker.connectionID,
            name: worker.connectionName,
            in: []
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        buildLayout()
        update(worker: worker, machineColor: self.machineAccentColor)
    }

    required init?(coder: NSCoder) { nil }

    private func buildLayout() {
        cardSurface.translatesAutoresizingMaskIntoConstraints = false
        cardSurface.wantsLayer = true
        cardSurface.layer?.cornerRadius = 11
        cardSurface.layer?.cornerCurve = .continuous
        cardSurface.layer?.borderWidth = 1
        cardSurface.layer?.masksToBounds = true
        addSubview(cardSurface)

        machineAccentBar.translatesAutoresizingMaskIntoConstraints = false
        machineAccentBar.wantsLayer = true
        machineAccentBar.layer?.cornerRadius = 1.5
        cardSurface.addSubview(machineAccentBar)

        doneMark.image = WorkspaceTheme.symbol("checkmark", size: 11, weight: .semibold, color: .systemGreen)
        for mark in [sign, doneMark] {
            mark.translatesAutoresizingMaskIntoConstraints = false
            cardSurface.addSubview(mark)
        }

        for label in [titleLabel, metaLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for label in [noticeLabel, bodyLabel] {
            label.isSelectable = false
            label.font = WorkspaceTheme.ui(13)
            label.cell?.truncatesLastVisibleLine = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        noticeLabel.font = WorkspaceTheme.ui(11.5)
        noticeLabel.textColor = WorkspaceTheme.attention
        noticeLabel.maximumNumberOfLines = 2

        for (button, action) in [
            (stopButton, #selector(stopTapped)), (openChatableButton, #selector(openChatableTapped)), (openTerminalButton, #selector(openTerminalTapped)),
        ] {
            button.target = self
            button.action = action
        }
        let actions = NSStackView(views: [openChatableButton, openTerminalButton, stopButton])
        actions.orientation = .horizontal
        actions.spacing = 2
        actions.detachesHiddenViews = true
        actions.translatesAutoresizingMaskIntoConstraints = false
        cardSurface.addSubview(actions)

        proofStrip.onOpenURL = { [weak self] url in
            if let onOpenURL = self?.onOpenURL {
                onOpenURL(url)
            } else {
                NSWorkspace.shared.open(url)
            }
        }

        let text = NSStackView(views: [titleLabel, metaLabel, noticeLabel, bodyLabel, proofStrip])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 6
        text.setCustomSpacing(2, after: titleLabel)
        text.setCustomSpacing(10, after: bodyLabel)
        text.detachesHiddenViews = true
        text.translatesAutoresizingMaskIntoConstraints = false
        cardSurface.addSubview(text, positioned: .below, relativeTo: actions)

        NSLayoutConstraint.activate([
            cardSurface.leadingAnchor.constraint(equalTo: leadingAnchor),
            cardSurface.trailingAnchor.constraint(equalTo: trailingAnchor),
            cardSurface.topAnchor.constraint(equalTo: topAnchor),
            cardSurface.bottomAnchor.constraint(equalTo: bottomAnchor),

            machineAccentBar.leadingAnchor.constraint(equalTo: cardSurface.leadingAnchor, constant: 4.5),
            machineAccentBar.topAnchor.constraint(equalTo: cardSurface.topAnchor, constant: Self.verticalInset),
            machineAccentBar.bottomAnchor.constraint(equalTo: cardSurface.bottomAnchor, constant: -Self.verticalInset),
            machineAccentBar.widthAnchor.constraint(equalToConstant: 3),

            sign.leadingAnchor.constraint(equalTo: cardSurface.leadingAnchor, constant: Self.leadingInset),
            sign.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            doneMark.centerXAnchor.constraint(equalTo: sign.centerXAnchor),
            doneMark.centerYAnchor.constraint(equalTo: sign.centerYAnchor),

            text.leadingAnchor.constraint(equalTo: cardSurface.leadingAnchor, constant: Self.textLeadingInset),
            text.trailingAnchor.constraint(equalTo: cardSurface.trailingAnchor, constant: -Self.trailingInset),
            text.topAnchor.constraint(equalTo: cardSurface.topAnchor, constant: Self.verticalInset),
            text.bottomAnchor.constraint(equalTo: cardSurface.bottomAnchor, constant: -Self.verticalInset),
            metaLabel.widthAnchor.constraint(lessThanOrEqualTo: text.widthAnchor),
            proofStrip.widthAnchor.constraint(equalTo: text.widthAnchor),

            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -8),
            actions.trailingAnchor.constraint(equalTo: cardSurface.trailingAnchor, constant: -10),
            actions.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
        ])

        setAccessibilityRole(.group)
        setAccessibilityIdentifier("chatable.cto.workerCard.\(worker.id.uuidString)")
    }

    override func layout() {
        let width = max(40, floor(bounds.width - Self.textLeadingInset - Self.trailingInset))
        for label in [noticeLabel, bodyLabel] where label.preferredMaxLayoutWidth != width { label.preferredMaxLayoutWidth = width }
        super.layout()
    }

    /// Skips the Markdown of the summary, the proofs on disk and a layout pass when nothing changed.
    func updateIfChanged(worker: CTOWorkerRecord, machineColor: NSColor) {
        guard worker != self.worker || machineColor != machineAccentColor else { return }
        update(worker: worker, machineColor: machineColor)
    }

    func update(worker: CTOWorkerRecord, machineColor: NSColor? = nil) {
        self.worker = worker
        if let machineColor {
            self.machineAccentColor = machineColor
        }

        sign.sign = worker.sign
        doneMark.isHidden = worker.status != .done
        titleLabel.stringValue = worker.name
        stopButton.isHidden = worker.status != .running
        setAccessibilityLabel("\(worker.name), \(worker.statusTitle)")
        toolTip = worker.statusTitle

        let turnCount = worker.turns.count > 1 ? ["\(worker.turns.count) tours"] : []
        let parts = worker.metaParts + turnCount
        let metaText = parts.joined(separator: " · ")
        if let machine = worker.connectionName?.nilIfBlank, let range = metaText.range(of: machine) {
            let attributed = NSMutableAttributedString(string: metaText, attributes: [
                .font: WorkspaceTheme.ui(11.5),
                .foregroundColor: WorkspaceTheme.muted,
            ])
            let nsRange = NSRange(range, in: metaText)
            attributed.addAttributes([
                .foregroundColor: machineAccentColor,
                .font: WorkspaceTheme.ui(11.5, weight: .medium),
            ], range: nsRange)
            metaLabel.attributedStringValue = attributed
        } else {
            metaLabel.stringValue = metaText
        }

        noticeLabel.stringValue = worker.launchNotice ?? ""
        noticeLabel.isHidden = worker.launchNotice == nil

        let body: String
        switch worker.status {
        case .running: body = worker.liveActivity?.nilIfBlank ?? "Travail en cours…"
        case .done: body = MarkdownRenderer.render(worker.lastSummary, style: .init(treatFirstLineAsTitle: false)).string
        case .error: body = worker.lastError?.nilIfBlank ?? "Erreur d’exécution"
        case .cancelled: body = ""
        }
        bodyLabel.stringValue = String(body.singleLine.prefix(320))
        bodyLabel.isHidden = bodyLabel.stringValue.isEmpty
        bodyLabel.maximumNumberOfLines = worker.status == .running ? 1 : 2
        switch worker.status {
        case .running, .cancelled: bodyLabel.textColor = WorkspaceTheme.muted
        case .done: bodyLabel.textColor = WorkspaceTheme.text
        case .error: bodyLabel.textColor = WorkspaceTheme.attention
        }
        proofStrip.update(links: worker.testLinks, screenshots: worker.screenshots)
        refreshHover()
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
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        // Don't hijack clicks on the action buttons or proof controls
        for btn in [stopButton, openChatableButton, openTerminalButton] where !btn.isHidden {
            let p = btn.convert(event.locationInWindow, from: nil)
            if btn.bounds.contains(p) { return }
        }
        if proofStrip.containsInteractiveControl(atWindowPoint: event.locationInWindow) {
            return
        }
        onInspect?(worker, self)
    }

    private func refreshHover() {
        WorkspaceTheme.fill(
            cardSurface,
            color: WorkspaceMachineAccent.tintedSurface(
                base: WorkspaceTheme.sidebar,
                accent: machineAccentColor,
                nightFraction: isHovered ? 0.14 : 0.07,
                dayFraction: isHovered ? 0.11 : 0.055
            )
        )
        WorkspaceTheme.setBorder(
            cardSurface,
            color: worker.status == .error
                ? WorkspaceTheme.attention.withAlphaComponent(0.55)
                : WorkspaceMachineAccent.tintedBorder(
                    accent: machineAccentColor,
                    nightAlpha: isHovered ? 0.56 : 0.34,
                    dayAlpha: isHovered ? 0.46 : 0.28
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
        // Faded rather than hidden: the room is kept, and VoiceOver still finds them.
        for button in [openChatableButton, openTerminalButton] { button.alphaValue = isHovered ? 1 : 0.35 }
    }

    @objc private func stopTapped() { onStop?(worker.id) }
    @objc private func openChatableTapped() { onOpenInChatable?(worker) }
    @objc private func openTerminalTapped() { onOpenInTerminal?(worker) }
}

// MARK: - Local Voice Bar & Settings Popover

final class CTOVoiceLevelMeterView: NSView {
    enum Style {
        case standard
        case compact

        var barCount: Int { 5 }
        var barWidth: CGFloat { self == .standard ? 3.0 : 2.0 }
        var spacing: CGFloat { self == .standard ? 2.5 : 2.2 }
        var size: NSSize { self == .standard ? NSSize(width: 26, height: 18) : NSSize(width: 22, height: 22) }
        var minHeight: CGFloat { self == .standard ? 3.5 : 3.5 }
        var maxHeight: CGFloat { self == .standard ? 16.5 : 14.5 }
        var weights: [CGFloat] {
            self == .standard ? [0.54, 0.86, 1.0, 0.84, 0.52] : [0.46, 0.82, 1.0, 0.80, 0.44]
        }
        var opacities: [Float] {
            self == .standard ? [0.74, 0.92, 1.0, 0.92, 0.74] : [0.78, 0.94, 1.0, 0.94, 0.78]
        }
    }

    enum Mode: Equatable {
        case idle
        case recording
        case assistantSpeaking
    }

    /// Signature solar orange for active user recording.
    static let recordingColor = WorkspaceTheme.accent
    /// Distinct luminous teal for CTO speech, contrasting clearly with solar orange recording.
    static let assistantSpeakingColor = WorkspaceTheme.color(0x2dd4bf, day: 0x0d9488)

    private let style: Style
    private var barLayers: [CALayer] = []
    private var currentHeights: [CGFloat]
    private var activeColor: NSColor = WorkspaceTheme.muted
    private(set) var mode: Mode = .idle
    private var targetLevel: Float = 0
    private var lastExternalLevelAt: TimeInterval = 0
    private var phaseTime: Double = 0.65
    private var animationTimer: Timer?

    var barHeights: [CGFloat] { currentHeights }
    var isAnimating: Bool { animationTimer != nil }

    init(style: Style = .standard) {
        self.style = style
        self.currentHeights = Array(repeating: style.minHeight, count: style.barCount)
        super.init(frame: NSRect(origin: .zero, size: style.size))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false

        let rootLayer = layer ?? CALayer()
        for idx in 0..<style.barCount {
            let bar = CALayer()
            bar.cornerRadius = style.barWidth / 2
            bar.cornerCurve = .continuous
            bar.opacity = style.opacities[idx]
            rootLayer.addSublayer(bar)
            barLayers.append(bar)
        }

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: style.size.width),
            heightAnchor.constraint(equalToConstant: style.size.height),
        ])
        applyColors()
        layoutBars()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        stopTimer()
    }

    override func layout() {
        super.layout()
        layoutBars()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopTimer()
        } else if mode != .idle {
            startTimerIfNeeded()
        }
    }

    func setMode(_ newMode: Mode, color: NSColor) {
        let modeChanged = mode != newMode
        mode = newMode
        activeColor = color
        applyColors()
        if modeChanged {
            if newMode != .assistantSpeaking {
                lastExternalLevelAt = 0
            }
            if newMode == .assistantSpeaking {
                // Start mid-wave so the very first frame already reads as live speech.
                phaseTime = 0.9
                stepAnimation(dt: 0.04, immediate: true)
            } else if newMode == .recording {
                phaseTime = 0.45
                stepAnimation(dt: 0.04, immediate: true)
            } else if newMode == .idle {
                targetLevel = 0
                stepAnimation(dt: 0.04, immediate: true)
            }
        }
        syncTimer()
    }

    func update(level: Float, activeColor: NSColor? = nil) {
        if let activeColor {
            self.activeColor = activeColor
            applyColors()
        }
        let clamped = max(0, min(1, level))
        targetLevel = clamped
        if clamped > 0.005 {
            lastExternalLevelAt = ProcessInfo.processInfo.systemUptime
        }
        if animationTimer == nil {
            stepAnimation(dt: 1.0 / 60.0, immediate: true)
        } else if mode == .recording {
            stepAnimation(dt: 1.0 / 60.0, immediate: false)
        }
        syncTimer()
    }

    /// Advances the internal wave by `dt` seconds. Exposed for deterministic animation tests.
    func advance(dt: TimeInterval) {
        stepAnimation(dt: dt, immediate: false)
    }

    private func syncTimer() {
        let needsMotion = mode != .idle || currentHeights.contains { abs($0 - style.minHeight) > 0.15 }
        if needsMotion && window != nil {
            startTimerIfNeeded()
        } else if !needsMotion {
            stopTimer()
        }
    }

    private func startTimerIfNeeded() {
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.stepAnimation(dt: 1.0 / 60.0, immediate: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func stopTimer() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    private func stepAnimation(dt: TimeInterval, immediate: Bool) {
        phaseTime += dt
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let now = ProcessInfo.processInfo.systemUptime
        let targets = computeTargetHeights(at: phaseTime, now: now, reduceMotion: reduceMotion)

        var stillMoving = false
        for idx in 0..<style.barCount {
            let target = targets[idx]
            if immediate {
                currentHeights[idx] = target
            } else {
                let current = currentHeights[idx]
                let rate: CGFloat
                switch mode {
                case .recording: rate = target >= current ? 0.42 : 0.28
                case .assistantSpeaking: rate = target >= current ? 0.28 : 0.18
                case .idle: rate = 0.24
                }
                let next = current + (target - current) * rate
                currentHeights[idx] = abs(next - target) < 0.05 ? target : next
            }
            if abs(currentHeights[idx] - style.minHeight) > 0.15 {
                stillMoving = true
            }
        }
        layoutBars()
        if mode == .idle && !stillMoving {
            stopTimer()
        }
    }

    private func computeTargetHeights(at t: Double, now: TimeInterval, reduceMotion: Bool) -> [CGFloat] {
        let span = style.maxHeight - style.minHeight
        switch mode {
        case .idle:
            let ambient = CGFloat(targetLevel)
            guard ambient > 0.02 else {
                return Array(repeating: style.minHeight, count: style.barCount)
            }
            return (0..<style.barCount).map { idx in
                style.minHeight + ambient * style.weights[idx] * span * 0.42
            }

        case .recording:
            let rawLevel = CGFloat(targetLevel)
            return (0..<style.barCount).map { idx in
                // Keep a subtle live floor during pauses so active recording is unmistakable at a glance.
                let floor: CGFloat = reduceMotion
                    ? 0.14
                    : (0.12 + 0.05 * CGFloat(sin(t * 5.2 + Double(idx) * 0.95)))
                let level = max(floor, rawLevel)
                let ripple: CGFloat
                if reduceMotion || rawLevel < 0.04 {
                    ripple = 1
                } else {
                    ripple = 0.88 + 0.16 * CGFloat(sin(t * 11.0 + Double(idx) * 1.15))
                }
                let energy = min(1, max(0, level * style.weights[idx] * ripple))
                return style.minHeight + energy * span
            }

        case .assistantSpeaking:
            let hasLiveLevel = targetLevel > 0.01 && (now - lastExternalLevelAt) < 0.45
            if reduceMotion {
                let amplitude = hasLiveLevel ? max(0.32, CGFloat(targetLevel)) : 0.52
                return (0..<style.barCount).map { idx in
                    style.minHeight + amplitude * style.weights[idx] * span
                }
            }
            // Organic speech cadence fallback when Apple native TTS (no PCM stream) is active.
            let speechCadence = CGFloat(0.56 + 0.26 * sin(t * 3.9) + 0.14 * sin(t * 6.7 + 1.2))
            let envelope: CGFloat = hasLiveLevel
                ? max(0.24, min(1.0, CGFloat(targetLevel) * 1.05))
                : max(0.28, min(0.95, speechCadence))

            return (0..<style.barCount).map { idx in
                // Travelling dual-harmonic wave so neighboring bars flow fluidly rather than moving in lockstep.
                let i = Double(idx)
                let primary = sin(t * 7.4 - i * 0.92)
                let secondary = sin(t * 11.8 + i * 1.48)
                let wave = CGFloat(0.62 + 0.25 * primary + 0.13 * secondary)
                let centerWeight = 0.42 + 0.58 * style.weights[idx]
                let normalized = min(1, max(0.08, envelope * wave * centerWeight))
                return style.minHeight + normalized * span
            }
        }
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let cg = activeColor.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for bar in barLayers {
                bar.backgroundColor = cg
            }
            CATransaction.commit()
        }
    }

    private func layoutBars() {
        let totalWidth = CGFloat(style.barCount) * style.barWidth + CGFloat(max(0, style.barCount - 1)) * style.spacing
        let startX = (bounds.width - totalWidth) / 2
        let midY = bounds.midY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, bar) in barLayers.enumerated() {
            let h = currentHeights[idx]
            let x = startX + CGFloat(idx) * (style.barWidth + style.spacing)
            bar.frame = CGRect(x: x, y: midY - h / 2, width: style.barWidth, height: h)
        }
        CATransaction.commit()
    }
}

/// Minimal live-activity voice strip above the composer: hidden at rest, showing only animated audio bars
/// (and live dictation text while recording, or a discreet cut icon while CTO speaks).
final class CTOVoiceBarView: NSView {
    var onInterruptSpeech: (() -> Void)?

    let levelMeter = CTOVoiceLevelMeterView()
    let goalBadge = CTOVoiceGoalBadgeView()
    let transcriptLabel = WorkspaceTheme.label("", size: 13, color: WorkspaceTheme.text, weight: .regular)
    let interruptButton = WorkspaceButton(symbol: "speaker.slash", help: "Couper la voix de CTO", symbolSize: 11)
    private var currentPhase: CTOVoicePhase = .off
    private var currentIntent: CTOVoiceDictationIntent = .standard

    static func shouldBeVisible(for phase: CTOVoicePhase) -> Bool {
        switch phase {
        case .userSpeaking, .dictationLocked, .transcribing, .assistantSpeaking, .error:
            return true
        case .off, .starting, .listening, .readyToHold, .readyToToggle, .thinking, .muted:
            return false
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        transcriptLabel.lineBreakMode = .byTruncatingHead
        transcriptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        transcriptLabel.isHidden = true

        goalBadge.translatesAutoresizingMaskIntoConstraints = false
        goalBadge.isHidden = true
        goalBadge.setAccessibilityIdentifier("chatable.voice.bar.goalBadge")

        interruptButton.target = self
        interruptButton.action = #selector(interruptTapped)
        interruptButton.isHidden = true
        interruptButton.setAccessibilityIdentifier("chatable.voice.interrupt")

        let leftStack = NSStackView(views: [levelMeter, goalBadge, transcriptLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 10
        leftStack.detachesHiddenViews = true
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        interruptButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(leftStack)
        addSubview(interruptButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            leftStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            leftStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: interruptButton.leadingAnchor, constant: -8),
            interruptButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            interruptButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            interruptButton.widthAnchor.constraint(equalToConstant: 24),
            interruptButton.heightAnchor.constraint(equalToConstant: 24),
        ])
        setAccessibilityIdentifier("chatable.voice.bar")
    }

    required init?(coder: NSCoder) { nil }

    func update(phase: CTOVoicePhase, isMuted: Bool) {
        currentPhase = phase
        interruptButton.isHidden = phase != .assistantSpeaking
        switch phase {
        case .error(let message):
            transcriptLabel.textColor = WorkspaceTheme.attention
            transcriptLabel.stringValue = message
            transcriptLabel.isHidden = message.isEmpty
        case .userSpeaking, .dictationLocked, .transcribing:
            transcriptLabel.textColor = WorkspaceTheme.text
            transcriptLabel.isHidden = transcriptLabel.stringValue.isEmpty
        default:
            transcriptLabel.stringValue = ""
            transcriptLabel.isHidden = true
        }
        levelMeter.setMode(meterMode(for: phase), color: meterColor(for: phase))
        if phase != .assistantSpeaking {
            levelMeter.update(level: 0)
        }
        syncGoalBadge()
        setAccessibilityLabel(phase.displayLabel)
    }

    func updateIntent(_ intent: CTOVoiceDictationIntent) {
        currentIntent = intent
        syncGoalBadge()
    }

    private func syncGoalBadge() {
        let activeDictation: Bool
        switch currentPhase {
        case .userSpeaking, .dictationLocked, .transcribing:
            activeDictation = true
        default:
            activeDictation = false
        }
        goalBadge.isHidden = !(activeDictation && currentIntent == .goal)
    }

    func updateTranscript(_ text: String) {
        guard case .userSpeaking = currentPhase else {
            if case .dictationLocked = currentPhase {
                setLiveTranscript(text)
            } else if case .transcribing = currentPhase {
                setLiveTranscript(text)
            } else if case .error = currentPhase {
                return
            } else {
                transcriptLabel.stringValue = ""
                transcriptLabel.isHidden = true
            }
            return
        }
        setLiveTranscript(text)
    }

    private func setLiveTranscript(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        transcriptLabel.textColor = WorkspaceTheme.text
        transcriptLabel.stringValue = trimmed
        transcriptLabel.isHidden = trimmed.isEmpty
    }

    func updateLevel(_ level: Float) {
        guard currentPhase != .assistantSpeaking else { return }
        levelMeter.update(level: level, activeColor: meterColor(for: currentPhase))
    }

    func updateSpeechLevel(_ level: Float) {
        guard currentPhase == .assistantSpeaking else { return }
        levelMeter.update(level: level, activeColor: CTOVoiceLevelMeterView.assistantSpeakingColor)
    }

    private func meterMode(for phase: CTOVoicePhase) -> CTOVoiceLevelMeterView.Mode {
        switch phase {
        case .userSpeaking, .dictationLocked: return .recording
        case .assistantSpeaking: return .assistantSpeaking
        default: return .idle
        }
    }

    private func meterColor(for phase: CTOVoicePhase) -> NSColor {
        switch phase {
        case .userSpeaking, .dictationLocked: return WorkspaceTheme.accent
        case .assistantSpeaking: return CTOVoiceLevelMeterView.assistantSpeakingColor
        case .muted, .error: return WorkspaceTheme.attention
        default: return WorkspaceTheme.muted.withAlphaComponent(0.75)
        }
    }

    @objc private func interruptTapped() { onInterruptSpeech?() }
}

final class CTOVoiceSettingsController: NSViewController, NSTextFieldDelegate {
    var onPreferencesChanged: ((CTOVoicePreferences) -> Void)?
    var onKeyCaptureActiveChanged: ((Bool) -> Void)?
    var onPreviewVoice: (() -> Void)?
    var canPreviewVoice = false
    static let preferredSize = NSSize(width: 390, height: 524)
    var onInstallRuntime: ((@escaping @Sendable (String) -> Void, @escaping @Sendable (Bool, String) -> Void) -> Void)?

    private var preferences: CTOVoicePreferences
    private var capabilities: CTOVoiceCapabilities

    private let triggerPopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let pushToTalkModePopup = WorkspacePopUpButton(frame: .zero, pullsDown: false)
    private let keyBindButton = WorkspaceButton("", emphasized: false)
    private let goalKeyBindButton = WorkspaceButton("", emphasized: false)
    private let clearGoalKeyButton = WorkspaceButton(symbol: "xmark", help: "Effacer le raccourci Mode Goal", symbolSize: 10)
    private let shortcutConflictLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.attention, weight: .regular)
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
    private var capturingTarget: CTOVoiceShortcutKind?
    private var captureSession = CTOVoiceKeyCaptureSession()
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

        for mode in CTOVoicePushToTalkMode.allCases {
            pushToTalkModePopup.addItem(withTitle: mode.title)
            pushToTalkModePopup.lastItem?.representedObject = mode.rawValue
        }
        pushToTalkModePopup.target = self
        pushToTalkModePopup.action = #selector(changed)
        pushToTalkModePopup.setAccessibilityIdentifier("chatable.voice.pushToTalkMode")

        keyBindButton.target = self
        keyBindButton.action = #selector(toggleStandardKeyCaptureTapped)
        keyBindButton.toolTip = "Cliquez puis appuyez sur la touche à maintenir pour parler (ex. Option droite, Fn, F5…)"
        keyBindButton.setAccessibilityIdentifier("chatable.voice.standardKeyBind")

        goalKeyBindButton.target = self
        goalKeyBindButton.action = #selector(toggleGoalKeyCaptureTapped)
        goalKeyBindButton.toolTip = "Cliquez puis appuyez sur la touche ou combinaison pour dicter directement en mode /goal"
        goalKeyBindButton.setAccessibilityIdentifier("chatable.voice.goalKeyBind")

        clearGoalKeyButton.target = self
        clearGoalKeyButton.action = #selector(clearGoalKeyTapped)
        clearGoalKeyButton.setAccessibilityIdentifier("chatable.voice.goalKeyClear")

        shortcutConflictLabel.maximumNumberOfLines = 2
        shortcutConflictLabel.lineBreakMode = .byWordWrapping
        shortcutConflictLabel.isHidden = true
        shortcutConflictLabel.setAccessibilityIdentifier("chatable.voice.shortcutConflict")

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
            row("Mode raccourci", pushToTalkModePopup),
            row("Touche PTT", keyBindButton),
            row("Touche Goal", goalKeyBindButton, clearGoalKeyButton),
            shortcutConflictLabel,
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
        if let idx = pushToTalkModePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == preferences.pushToTalkMode.rawValue }) {
            pushToTalkModePopup.selectItem(at: idx)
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
        let isToggle = preferences.pushToTalkMode == .toggle
        pushToTalkModePopup.isEnabled = isPTT || preferences.goalPushToTalkKey != nil
        keyBindButton.isEnabled = isPTT
        keyBindButton.toolTip = isToggle
            ? "Cliquez puis appuyez sur la touche à utiliser pour démarrer et arrêter la dictée"
            : "Cliquez puis appuyez sur la touche à maintenir pour parler (ex. Option droite, Fn, F5…)"
        doubleTapCheckbox.isHidden = isToggle
        doubleTapCheckbox.isEnabled = isPTT && !isToggle
        doubleTapCheckbox.state = preferences.doubleTapToLock ? .on : .off
        keyBindButton.title = capturingTarget == .standard ? "Appuyez sur une touche…" : preferences.pushToTalkKey.displayLabel
        keyBindButton.emphasized = capturingTarget == .standard
        goalKeyBindButton.title = capturingTarget == .goal ? "Appuyez sur une touche…" : (preferences.goalPushToTalkKey?.displayLabel ?? "Non défini")
        goalKeyBindButton.emphasized = capturingTarget == .goal
        clearGoalKeyButton.isHidden = preferences.goalPushToTalkKey == nil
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

    @objc private func toggleStandardKeyCaptureTapped() {
        toggleKeyCapture(for: .standard)
    }

    @objc private func toggleGoalKeyCaptureTapped() {
        toggleKeyCapture(for: .goal)
    }

    @objc private func clearGoalKeyTapped() {
        stopKeyCapture()
        shortcutConflictLabel.stringValue = ""
        shortcutConflictLabel.isHidden = true
        preferences.goalPushToTalkKey = nil
        onPreferencesChanged?(preferences)
        syncControls()
    }

    private func toggleKeyCapture(for target: CTOVoiceShortcutKind) {
        if capturingTarget == target {
            stopKeyCapture()
            syncControls()
            return
        }
        stopKeyCapture()
        shortcutConflictLabel.stringValue = ""
        shortcutConflictLabel.isHidden = true
        capturingTarget = target
        captureSession.reset()
        onKeyCaptureActiveChanged?(true)
        syncControls()
        captureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self, let activeTarget = self.capturingTarget else { return event }
            switch self.captureSession.process(event) {
            case .none:
                return event.type == .keyDown ? nil : event
            case .cancelled:
                self.stopKeyCapture()
                self.syncControls()
                return nil
            case .captured(let captured):
                if let conflict = self.preferences.shortcutConflict(for: captured, kind: activeTarget) {
                    self.shortcutConflictLabel.stringValue = "\(captured.displayLabel) est déjà utilisé par \(conflict)."
                    self.shortcutConflictLabel.isHidden = false
                    return event.type == .keyDown ? nil : event
                }
                self.shortcutConflictLabel.stringValue = ""
                self.shortcutConflictLabel.isHidden = true
                self.preferences.setShortcut(captured, for: activeTarget)
                self.stopKeyCapture()
                self.onPreferencesChanged?(self.preferences)
                self.syncControls()
                return event.type == .keyDown ? nil : event
            }
        }
    }

    private func stopKeyCapture() {
        if let monitor = captureMonitor {
            NSEvent.removeMonitor(monitor)
            captureMonitor = nil
        }
        captureSession.reset()
        if capturingTarget != nil {
            capturingTarget = nil
            onKeyCaptureActiveChanged?(false)
        }
    }

    @objc private func changed() {
        if let raw = triggerPopup.selectedItem?.representedObject as? String, let mode = CTOVoiceTriggerMode(rawValue: raw) {
            preferences.triggerMode = mode
        }
        if let raw = pushToTalkModePopup.selectedItem?.representedObject as? String, let mode = CTOVoicePushToTalkMode(rawValue: raw) {
            preferences.pushToTalkMode = mode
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
    /// Returns false when the folder is already part of the scope.
    var onAddTarget: ((CTOScopeTarget) -> Bool)?
    var onRemoveTarget: ((UUID) -> Void)?
    var onPickRemoteFolder: ((SSHConnection, @escaping (String) -> Void) -> Void)?

    /// `nil` when the CTO only has enabled projects, none of them being its own folder.
    private var primaryDirectory: String?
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
        primaryDirectory: String?,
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

        for primaryView in [primarySectionLabel, primaryRow, divider, extrasLabel] { primaryView.isHidden = primaryDirectory == nil }
        if primaryDirectory == nil { emptyTargetsLabel.stringValue = "Aucun projet activé." }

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
        main.detachesHiddenViews = true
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
        let primaryDirectory = primaryDirectory ?? ""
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
        icon.image = WorkspaceTheme.symbol(target.isRemote ? MachinePresentation.remoteSymbol : "folder", size: 11.5, weight: .medium, color: target.isRemote ? WorkspaceTheme.accent : WorkspaceTheme.muted)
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
        panel.directoryURL = URL(fileURLWithPath: ((primaryDirectory ?? "") as NSString).expandingTildeInPath)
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
            add(target)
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
            item.image = NSImage(systemSymbolName: MachinePresentation.remoteSymbol, accessibilityDescription: nil)
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: addSSHButton.bounds.height + 4), in: addSSHButton)
    }

    @objc private func pickRemoteMachine(_ sender: NSMenuItem) {
        guard let conn = sender.representedObject as? SSHConnection else { return }
        onPickRemoteFolder?(conn) { [weak self] chosenPath in
            guard let self else { return }
            let target = CTOScopeTarget(directory: chosenPath, connectionID: conn.id, connectionName: conn.name)
            self.add(target)
            self.refresh()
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
            item.image = NSImage(systemSymbolName: proj.connectionID == nil ? "folder" : MachinePresentation.remoteSymbol, accessibilityDescription: nil)
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: addProjectButton.bounds.height + 4), in: addProjectButton)
    }

    @objc private func selectExistingProject(_ sender: NSMenuItem) {
        guard let proj = sender.representedObject as? ExistingProjectOption else { return }
        add(CTOScopeTarget(projectName: proj.name, path: proj.path,
                           connectionID: proj.connectionID, connectionName: proj.connectionName))
        refresh()
    }

    private func add(_ target: CTOScopeTarget) {
        if onAddTarget?(target) == true { targets.append(target) }
    }

    @objc private func removeTargetTapped(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
        targets.removeAll { $0.id == id }
        onRemoveTarget?(id)
        refresh()
    }
}
