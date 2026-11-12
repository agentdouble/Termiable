import AppKit

/// Shows the night scene behind empty states. The bitmap is painted off the main
/// thread for the current size and appearance, and released whenever the view is
/// hidden, so terminals never pay for it.
final class NocturneBackdrop: NSView {
    private static let queue = DispatchQueue(label: "Termish.Nocturne", qos: .userInitiated)
    private struct Key: Equatable {
        let pixels: CGSize
        let night: Bool
    }
    private var rendered: Key?
    private var pending: Key?
    private var renderTask: DispatchWorkItem?
    private var generation = 0
    /// AppKit owns the view's own layer contents, so the painting lives in a sublayer.
    private let painting = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        painting.contentsGravity = .resizeAspectFill
        painting.masksToBounds = true
        layer?.addSublayer(painting)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        painting.frame = bounds
        CATransaction.commit()
    }

    private var isNight: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    private var palette: NocturnePainting.Palette { isNight ? .night : .day }

    override func updateLayer() {
        layer?.backgroundColor = Self.cgColor(palette.deepSky)
        guard let key = currentKey(), key != rendered, key != pending else { return }
        if rendered?.night == key.night {
            // Same appearance at a new size: keep the stretched painting until resizing settles.
            scheduleRender()
        } else {
            render(key)
        }
    }

    private func currentKey() -> Key? {
        guard let window, !isHiddenOrHasHiddenAncestor, bounds.width.isFinite, bounds.height.isFinite,
              bounds.width >= 1, bounds.height >= 1 else { return nil }
        let scale = Self.rasterScale(for: bounds.size, backingScale: window.backingScaleFactor)
        return Key(pixels: CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded()),
                   night: isNight)
    }

    private func scheduleRender() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(renderCurrentSize), object: nil)
        perform(#selector(renderCurrentSize), with: nil, afterDelay: 0.15)
    }

    @objc private func renderCurrentSize() {
        guard !inLiveResize else { return }
        if let key = currentKey(), key != rendered, key != pending { render(key) }
    }

    private func render(_ key: Key) {
        renderTask?.cancel()
        generation += 1
        let ticket = generation
        pending = key
        let painting = NocturnePainting(palette: key.night ? .night : .day)
        let size = bounds.size
        let scale = Self.rasterScale(for: size, backingScale: window?.backingScaleFactor ?? 2)
        let task = DispatchWorkItem { [weak self] in
            let image = painting.render(size: size, scale: scale)
            DispatchQueue.main.async {
                guard let self, ticket == self.generation else { return }
                self.renderTask = nil
                self.pending = nil
                guard !self.isHiddenOrHasHiddenAncestor, self.window != nil else { return }
                self.rendered = key
                self.painting.contents = image
            }
        }
        renderTask = task
        Self.queue.async(execute: task)
    }

    /// A decorative backdrop needs at most 16 MiB of RGBA pixels, even on a 6K display.
    static func rasterScale(for size: CGSize, backingScale: CGFloat) -> CGFloat {
        min(backingScale, 2_048 / max(1, max(size.width, size.height)))
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidHide() {
        super.viewDidHide()
        release()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { release() } else { needsDisplay = true }
    }

    /// Drops the bitmap; the next display paints it again.
    private func release() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(renderCurrentSize), object: nil)
        renderTask?.cancel()
        renderTask = nil
        generation += 1
        pending = nil
        rendered = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        painting.contents = nil
        CATransaction.commit()
    }

    var hasPainting: Bool { painting.contents != nil }

    private static func cgColor(_ hex: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}

/// The night scene with a card standing on the ground, just below the lamp.
final class NocturneStage: NSView {
    let backdrop = NocturneBackdrop()
    let card = NSView()
    private var cardTop: NSLayoutConstraint?

    init(content: NSView) {
        super.init(frame: .zero)
        WorkspaceTheme.fill(card, color: WorkspaceTheme.card)
        WorkspaceTheme.setBorder(card, color: WorkspaceTheme.border)
        card.layer?.borderWidth = 1
        card.layer?.cornerRadius = 14
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = 0.28
        card.layer?.shadowRadius = 18
        card.layer?.shadowOffset = CGSize(width: 0, height: -6)

        for child in [backdrop, card, content] {
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(backdrop)
        addSubview(card)
        card.addSubview(content)
        let top = card.topAnchor.constraint(equalTo: topAnchor)
        top.priority = .defaultHigh
        cardTop = top
        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            top,
            card.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 16),
            card.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -16),
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        // The card's top sits a little below the lamp's foot.
        cardTop?.constant = newSize.height - NocturnePainting.Layout.groundHeight(for: newSize.height) + 22
        super.setFrameSize(newSize)
    }
}
