import AppKit
import AppUI

/// Sober, direct strip of clickable screenshot thumbnails and link pills attached to a CTO worker.
final class CTOWorkerProofStripView: NSView {
    var onOpenURL: ((URL) -> Void)?

    private(set) var linkButtons: [CTOWorkerLinkPillButton] = []
    private(set) var screenshotViews: [CTOWorkerScreenshotThumbView] = []

    private let thumbnailSize: NSSize
    private let maxCharsPerLinkRow: Int
    private let containerStack = NSStackView()
    private let screenshotsRow = NSStackView()
    private let linksStack = NSStackView()

    private var renderedLinks: [CTOWorkerLink] = []
    private var renderedScreenshots: [CTOWorkerScreenshot] = []

    init(
        thumbnailSize: NSSize = NSSize(width: 88, height: 56),
        maxCharsPerLinkRow: Int = 48
    ) {
        self.thumbnailSize = thumbnailSize
        self.maxCharsPerLinkRow = maxCharsPerLinkRow
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true

        screenshotsRow.orientation = .horizontal
        screenshotsRow.alignment = .centerY
        screenshotsRow.spacing = 6
        screenshotsRow.translatesAutoresizingMaskIntoConstraints = false
        screenshotsRow.isHidden = true

        linksStack.orientation = .vertical
        linksStack.alignment = .leading
        linksStack.spacing = 5
        linksStack.translatesAutoresizingMaskIntoConstraints = false
        linksStack.isHidden = true

        containerStack.orientation = .vertical
        containerStack.alignment = .leading
        containerStack.spacing = 6
        containerStack.detachesHiddenViews = true
        containerStack.translatesAutoresizingMaskIntoConstraints = false
        containerStack.addArrangedSubview(screenshotsRow)
        containerStack.addArrangedSubview(linksStack)
        addSubview(containerStack)

        NSLayoutConstraint.activate([
            containerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            containerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            containerStack.topAnchor.constraint(equalTo: topAnchor),
            containerStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        setAccessibilityRole(.group)
        setAccessibilityIdentifier("chatable.cto.workerProof")
    }

    required init?(coder: NSCoder) { nil }

    func update(
        links: [CTOWorkerLink],
        screenshots: [CTOWorkerScreenshot],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        let validLinks = links.filter { $0.resolvedURL != nil }
        let validScreenshots = screenshots.filter { fileExists($0.fileURL.path) }

        if validLinks == renderedLinks && validScreenshots == renderedScreenshots {
            isHidden = validLinks.isEmpty && validScreenshots.isEmpty
            return
        }

        renderedLinks = validLinks
        renderedScreenshots = validScreenshots

        rebuildScreenshots(validScreenshots)
        rebuildLinks(validLinks)
        isHidden = screenshotViews.isEmpty && linkButtons.isEmpty
    }

    func refreshThemeColors() {
        screenshotViews.forEach { $0.refreshThemeColors() }
        linkButtons.forEach { $0.refreshThemeColors() }
    }

    func containsInteractiveControl(atWindowPoint windowPoint: NSPoint) -> Bool {
        guard !isHidden else { return false }
        for button in linkButtons where !button.isHidden {
            let local = button.convert(windowPoint, from: nil)
            if button.bounds.contains(local) { return true }
        }
        for thumb in screenshotViews where !thumb.isHidden {
            let local = thumb.convert(windowPoint, from: nil)
            if thumb.bounds.contains(local) { return true }
        }
        return false
    }

    private func rebuildScreenshots(_ screenshots: [CTOWorkerScreenshot]) {
        for view in screenshotsRow.arrangedSubviews {
            screenshotsRow.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        screenshotViews.removeAll()
        screenshotsRow.isHidden = screenshots.isEmpty

        for (index, screenshot) in screenshots.prefix(CTOWorkerArtifactsExtractor.maxScreenshots).enumerated() {
            let thumb = CTOWorkerScreenshotThumbView(screenshot: screenshot, size: thumbnailSize)
            thumb.setAccessibilityIdentifier("chatable.cto.workerScreenshot.\(index)")
            thumb.onOpen = { [weak self] url in
                self?.openURL(url)
            }
            screenshotsRow.addArrangedSubview(thumb)
            screenshotViews.append(thumb)
        }
    }

    private func rebuildLinks(_ links: [CTOWorkerLink]) {
        for view in linksStack.arrangedSubviews {
            linksStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        linkButtons.removeAll()
        linksStack.isHidden = links.isEmpty
        guard !links.isEmpty else { return }

        var rows: [[CTOWorkerLink]] = []
        var currentRow: [CTOWorkerLink] = []
        var currentChars = 0

        for link in links.prefix(CTOWorkerArtifactsExtractor.maxLinks) {
            let weight = min(30, link.title.count) + 5
            if !currentRow.isEmpty && (currentChars + weight > maxCharsPerLinkRow || currentRow.count >= 3) {
                rows.append(currentRow)
                currentRow = [link]
                currentChars = weight
            } else {
                currentRow.append(link)
                currentChars += weight
            }
        }
        if !currentRow.isEmpty { rows.append(currentRow) }

        var index = 0
        for rowLinks in rows {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.alignment = .centerY
            rowStack.spacing = 6
            rowStack.translatesAutoresizingMaskIntoConstraints = false
            for link in rowLinks {
                let pill = CTOWorkerLinkPillButton(link: link)
                pill.setAccessibilityIdentifier("chatable.cto.workerLink.\(index)")
                pill.onOpen = { [weak self] url in
                    self?.openURL(url)
                }
                rowStack.addArrangedSubview(pill)
                linkButtons.append(pill)
                index += 1
            }
            linksStack.addArrangedSubview(rowStack)
        }
    }

    private func openURL(_ url: URL) {
        if let onOpenURL {
            onOpenURL(url)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Clickable rounded thumbnail for a worker screenshot.
final class CTOWorkerScreenshotThumbView: NSView {
    let screenshot: CTOWorkerScreenshot
    var onOpen: ((URL) -> Void)?

    private let imageView = NSImageView()
    private var isHovered = false { didSet { refreshThemeColors() } }
    private var tracking: NSTrackingArea?

    init(screenshot: CTOWorkerScreenshot, size: NSSize) {
        self.screenshot = screenshot
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        toolTip = screenshot.displayTitle == screenshot.path
            ? screenshot.path
            : "\(screenshot.displayTitle)\n\(screenshot.path)"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(screenshot.displayTitle)

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        if let image = NSImage(contentsOfFile: screenshot.fileURL.path) {
            imageView.image = image
        } else {
            imageView.image = WorkspaceTheme.symbol("photo", size: 16, weight: .regular, color: WorkspaceTheme.muted)
            imageView.imageScaling = .scaleProportionallyDown
        }
        addSubview(imageView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size.width),
            heightAnchor.constraint(equalToConstant: size.height),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        refreshThemeColors()
    }

    required init?(coder: NSCoder) { nil }

    func refreshThemeColors() {
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        let borderColor = isHovered
            ? WorkspaceTheme.accent.withAlphaComponent(0.75)
            : WorkspaceTheme.border
        WorkspaceTheme.setBorder(self, color: borderColor)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshThemeColors()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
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
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onOpen?(screenshot.fileURL)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onOpen?(screenshot.fileURL)
        return true
    }
}

/// Clickable pill button opening a testable URL or local app/file in one click.
final class CTOWorkerLinkPillButton: NSButton {
    let link: CTOWorkerLink
    var onOpen: ((URL) -> Void)?

    private var isHovered = false { didSet { refreshThemeColors() } }
    private var tracking: NSTrackingArea?

    init(link: CTOWorkerLink) {
        self.link = link
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .inline
        setButtonType(.momentaryChange)
        imagePosition = .imageLeading
        imageHugsTitle = true
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1

        title = link.title
        font = WorkspaceTheme.ui(11.5, weight: .medium)
        lineBreakMode = .byTruncatingTail
        toolTip = link.target
        setAccessibilityLabel(link.title)
        target = self
        action = #selector(tapped)

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            widthAnchor.constraint(lessThanOrEqualToConstant: 230),
        ])

        refreshThemeColors()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: min(230, ceil(base.width) + 16), height: 24)
    }

    func refreshThemeColors() {
        let fillColor = isHovered ? WorkspaceTheme.selected : WorkspaceTheme.canvas
        let borderColor = isHovered ? WorkspaceTheme.accent.withAlphaComponent(0.55) : WorkspaceTheme.border
        let tintColor = isHovered ? WorkspaceTheme.accent : WorkspaceTheme.text
        WorkspaceTheme.fill(self, color: fillColor)
        WorkspaceTheme.setBorder(self, color: borderColor)
        image = WorkspaceTheme.symbol(link.symbolName, size: 11, weight: .medium, color: WorkspaceTheme.accent)
        attributedTitle = NSAttributedString(
            string: " " + link.title,
            attributes: [
                .font: WorkspaceTheme.ui(11.5, weight: .medium),
                .foregroundColor: tintColor,
            ]
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshThemeColors()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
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

    @objc private func tapped() {
        guard let url = link.resolvedURL else { return }
        onOpen?(url)
    }
}
