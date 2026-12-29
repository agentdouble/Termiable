import AppKit
import AppUI

final class CTOVoiceFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Root of the overlay: a translucent blur without border or shadow, which reports hovering.
final class CTOVoiceOverlayBackdrop: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private let blur = NSVisualEffectView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.maskImage = Self.roundedMask(radius: 14)
        blur.frame = bounds
        blur.autoresizingMask = [.width, .height]
        addSubview(blur)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self
        ))
        refreshTransparency()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }

    func refreshTransparency() {
        blur.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.8
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// State of the voice mode as one icon. While recording, a halo follows the microphone level;
/// a ring around it means the recording goes on without holding the key.
/// While CTO speaks, animated audio bars replace the static speaker glyph.
final class CTOVoicePhaseIconView: NSView {
    private let halo = NSView()
    private let ring = NSView()
    private let imageView = NSImageView()
    let speakingMeter = CTOVoiceLevelMeterView(style: .compact)
    private(set) var symbolName = ""
    private var isRecording = false
    private var isAssistantSpeaking = false
    private var shown: (phase: CTOVoicePhase, isReviewing: Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        halo.frame = bounds
        halo.wantsLayer = true
        halo.layer?.cornerRadius = bounds.width / 2
        halo.isHidden = true
        WorkspaceTheme.fill(halo, color: WorkspaceTheme.accent)
        addSubview(halo)
        ring.frame = bounds
        ring.wantsLayer = true
        ring.layer?.cornerRadius = bounds.width / 2
        ring.layer?.borderWidth = 1
        ring.isHidden = true
        WorkspaceTheme.setBorder(ring, color: WorkspaceTheme.accent)
        addSubview(ring)
        imageView.frame = bounds
        imageView.imageScaling = .scaleNone
        addSubview(imageView)
        speakingMeter.translatesAutoresizingMaskIntoConstraints = true
        speakingMeter.frame = bounds
        speakingMeter.isHidden = true
        addSubview(speakingMeter)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    func update(phase: CTOVoicePhase, isReviewing: Bool) {
        // Called again for every dictated word: keep the meter at its current level.
        if let shown, shown == (phase, isReviewing) { return }
        shown = (phase, isReviewing)
        let color: NSColor
        isRecording = false
        isAssistantSpeaking = false
        if isReviewing {
            (symbolName, color) = ("pencil", WorkspaceTheme.text)
        } else {
            switch phase {
            case .userSpeaking, .dictationLocked:
                (symbolName, color) = ("mic.fill", CTOVoiceLevelMeterView.recordingColor)
                isRecording = true
            case .assistantSpeaking:
                (symbolName, color) = ("speaker.wave.2.fill", CTOVoiceLevelMeterView.assistantSpeakingColor)
                isAssistantSpeaking = true
            case .muted: (symbolName, color) = ("mic.slash.fill", WorkspaceTheme.muted)
            case .error: (symbolName, color) = ("exclamationmark.triangle.fill", WorkspaceTheme.attention)
            case .starting, .transcribing, .thinking: (symbolName, color) = ("ellipsis", WorkspaceTheme.text)
            case .listening, .readyToHold, .readyToToggle, .off: (symbolName, color) = ("mic", WorkspaceTheme.muted)
            }
        }
        imageView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        imageView.contentTintColor = color
        let showsMeter = isRecording || isAssistantSpeaking
        imageView.isHidden = showsMeter
        speakingMeter.isHidden = !showsMeter
        if isRecording {
            speakingMeter.setMode(.recording, color: CTOVoiceLevelMeterView.recordingColor)
        } else if isAssistantSpeaking {
            speakingMeter.setMode(.assistantSpeaking, color: CTOVoiceLevelMeterView.assistantSpeakingColor)
        } else {
            speakingMeter.setMode(.idle, color: WorkspaceTheme.muted)
        }
        WorkspaceTheme.fill(halo, color: CTOVoiceLevelMeterView.assistantSpeakingColor)
        halo.isHidden = !isAssistantSpeaking
        halo.alphaValue = 0.14
        ring.isHidden = true
        let label = isReviewing ? "Texte à relire" : phase.displayLabel
        toolTip = label
        setAccessibilityLabel(label)
        if isRecording { updateLevel(0) }
    }

    func updateLevel(_ level: Float) {
        guard isRecording else { return }
        let clamped = max(0, min(1, level))
        speakingMeter.update(level: clamped, activeColor: CTOVoiceLevelMeterView.recordingColor)
    }

    func updateSpeechLevel(_ level: Float) {
        guard isAssistantSpeaking else { return }
        let clamped = max(0, min(1, level))
        speakingMeter.update(level: clamped, activeColor: CTOVoiceLevelMeterView.assistantSpeakingColor)
        halo.alphaValue = CGFloat(0.12 + clamped * 0.24)
    }
}

/// Compact pill badge shown on the floating voice overlay, composer voice bar, and `/goal` user bubbles.
final class CTOVoiceGoalBadgeView: NSView {
    private let iconView = NSImageView()
    private let label: NSTextField
    private static let badgeHeight: CGFloat = 20
    private static let leadingPadding: CGFloat = 6
    private static let trailingPadding: CGFloat = 7
    private static let spacing: CGFloat = 4
    private static let iconSize: CGFloat = 12

    init(title: String = "Goal", frame: NSRect = .zero) {
        self.label = WorkspaceTheme.label(title, size: 11, color: WorkspaceTheme.accent, weight: .semibold)
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Mode Goal")
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)

        iconView.imageScaling = .scaleNone
        addSubview(iconView)
        addSubview(label)

        refreshAppearance()
        self.frame.size = intrinsicContentSize
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override var intrinsicContentSize: NSSize {
        let labelSize = label.fittingSize
        let width = ceil(Self.leadingPadding + Self.iconSize + Self.spacing + labelSize.width + Self.trailingPadding)
        return NSSize(width: width, height: Self.badgeHeight)
    }

    override var fittingSize: NSSize { intrinsicContentSize }

    override func layout() {
        super.layout()
        let labelSize = label.fittingSize
        iconView.frame = NSRect(
            x: Self.leadingPadding,
            y: floor((bounds.height - Self.iconSize) / 2),
            width: Self.iconSize,
            height: Self.iconSize
        )
        label.frame = NSRect(
            x: Self.leadingPadding + Self.iconSize + Self.spacing,
            y: floor((bounds.height - labelSize.height) / 2),
            width: ceil(labelSize.width),
            height: ceil(labelSize.height)
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        WorkspaceTheme.fill(self, color: WorkspaceTheme.accent.withAlphaComponent(0.18))
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.accent.withAlphaComponent(0.42))
        iconView.image = WorkspaceTheme.symbol("target", size: 10, weight: .semibold, color: WorkspaceTheme.accent)
        label.textColor = WorkspaceTheme.accent
        needsLayout = true
    }
}

final class CTOVoiceOverlayTextView: NSTextView {
    var onClickToEdit: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if isEditable { onClickToEdit?() }
        super.mouseDown(with: event)
    }
}

/// Wrapped text of bounded height, which keeps its last lines in view.
final class CTOVoiceOverlayTextArea: NSScrollView {
    let textView = CTOVoiceOverlayTextView(frame: NSRect(x: 0, y: 0, width: CTOVoiceOverlayLayout.textWidth, height: 0))
    private let fade = CAGradientLayer()

    private static let attributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        // A fixed line height keeps whole lines visible, even with emoji or fallback fonts.
        paragraph.minimumLineHeight = CTOVoiceOverlayLayout.lineHeight
        paragraph.maximumLineHeight = CTOVoiceOverlayLayout.lineHeight
        return [.font: WorkspaceTheme.ui(13), .foregroundColor: WorkspaceTheme.text, .paragraphStyle: paragraph]
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = false
        hasHorizontalScroller = false
        verticalScrollElasticity = .none
        wantsLayer = true

        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isEditable = false
        textView.isSelectable = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CTOVoiceOverlayLayout.textWidth, height: .greatestFiniteMagnitude)
        textView.insertionPointColor = WorkspaceTheme.accent
        textView.typingAttributes = Self.attributes
        documentView = textView

        // Layer coordinates of a flipped view: 0 is the top edge.
        fade.colors = [NSColor.black.withAlphaComponent(0.25).cgColor, NSColor.black.cgColor]
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
    }

    required init?(coder: NSCoder) { nil }

    /// Read-only dictation lets the mouse through, so the panel can be dragged by its text.
    override func hitTest(_ point: NSPoint) -> NSView? {
        textView.isSelectable ? super.hitTest(point) : nil
    }

    var text: String {
        get { textView.string }
        set {
            guard textView.string != newValue else { return }
            textView.textStorage?.setAttributedString(NSAttributedString(string: newValue, attributes: Self.attributes))
            textView.typingAttributes = Self.attributes
            textView.undoManager?.removeAllActions(withTarget: textView)
        }
    }

    var fullTextHeight: CGFloat {
        guard let manager = textView.layoutManager, let container = textView.textContainer else { return 0 }
        manager.ensureLayout(for: container)
        return max(manager.usedRect(for: container).maxY, manager.extraLineFragmentRect.maxY)
    }

    var isAtEnd: Bool { contentView.bounds.maxY >= textView.frame.height - 1 }

    func scrollToEnd() {
        textView.sizeToFit()
        contentView.scroll(to: NSPoint(x: 0, y: max(0, textView.frame.height - contentView.bounds.height)))
        reflectScrolledClipView(contentView)
    }

    /// Softens the first visible line when earlier words are above it.
    func updateFade(enabled: Bool) {
        guard enabled, let layer, contentView.bounds.minY > 1, bounds.height > 0 else {
            self.layer?.mask = nil
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = layer.bounds
        fade.locations = [0, NSNumber(value: Double(CTOVoiceOverlayLayout.lineHeight / bounds.height))]
        layer.mask = fade
        CATransaction.commit()
    }
}
