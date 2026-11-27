import AppKit

final class KanbanCardView: NSView, NSDraggingSource {
    static let dragPasteboardType = NSPasteboard.PasteboardType("com.agentdouble.termia.kanban-ticket")

    let ticket: KanbanTicket
    var onEdit: ((KanbanTicket) -> Void)?
    var onMove: ((UUID, KanbanStatus) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    private var hovered = false { didSet { updateBorder() } }
    private var trackingArea: NSTrackingArea?
    private var mouseDownPoint: NSPoint?
    private var didDrag = false
    private var prButtons: [NSButton] = []

    init(ticket: KanbanTicket, showProject: Bool) {
        self.ticket = ticket
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        layer?.borderWidth = 1
        layer?.cornerRadius = 8
        updateBorder()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
        ])

        // Row 1: Title (+ optional attention indicator)
        let titleLabel = WorkspaceTheme.label(ticket.title, size: 12.5, color: WorkspaceTheme.text, weight: .semibold)
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.usesSingleLineMode = false
        titleLabel.cell?.wraps = true
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        if ticket.hasAttentionState {
            let header = NSStackView()
            header.orientation = .horizontal
            header.alignment = .top
            header.spacing = 6
            titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let mark = NSImageView()
            mark.image = WorkspaceTheme.symbol("exclamationmark.circle", size: 12.5, weight: .semibold, color: WorkspaceTheme.attention)
            mark.setContentHuggingPriority(.required, for: .horizontal)
            mark.setContentCompressionResistancePriority(.required, for: .horizontal)
            header.addArrangedSubview(titleLabel)
            header.addArrangedSubview(mark)
            stack.addArrangedSubview(header)
            header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else {
            stack.addArrangedSubview(titleLabel)
            titleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // Row 2: Live progress or error (only when present)
        if let error = ticket.error, !error.isEmpty {
            let errorLabel = WorkspaceTheme.label(error, size: 11, color: WorkspaceTheme.attention, weight: .medium)
            errorLabel.maximumNumberOfLines = 2
            errorLabel.lineBreakMode = .byTruncatingTail
            errorLabel.usesSingleLineMode = false
            errorLabel.cell?.wraps = true
            errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(errorLabel)
            errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else if let progress = ticket.progress, !progress.isEmpty {
            let color = ticket.status == .inProgress ? WorkspaceTheme.accent : WorkspaceTheme.muted
            let progressLabel = WorkspaceTheme.label(progress, size: 11, color: color, weight: .regular)
            progressLabel.maximumNumberOfLines = 2
            progressLabel.lineBreakMode = .byTruncatingTail
            progressLabel.usesSingleLineMode = false
            progressLabel.cell?.wraps = true
            progressLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(progressLabel)
            progressLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // Row 3: Compact metadata (project name and/or clickable PR link chips / branch)
        let urls = ticket.effectivePRURLs.compactMap { raw -> (String, URL)? in
            guard let url = KanbanTicket.validWebURL(raw) else { return nil }
            return (raw, url)
        }
        let projectText = showProject ? ticket.displayProjectName : nil
        let branchText = urls.isEmpty ? ticket.branch : nil

        if projectText != nil || !urls.isEmpty || branchText != nil {
            let meta = NSStackView()
            meta.orientation = .horizontal
            meta.alignment = .centerY
            meta.spacing = 6

            if let projectText {
                let projectLabel = WorkspaceTheme.label(projectText, size: 10.5, color: WorkspaceTheme.muted, weight: .medium)
                projectLabel.lineBreakMode = .byTruncatingTail
                projectLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                meta.addArrangedSubview(projectLabel)
            } else if let branchText {
                let branchLabel = WorkspaceTheme.label(branchText, size: 10, color: WorkspaceTheme.muted, weight: .regular)
                branchLabel.font = WorkspaceTheme.mono(10, weight: .regular)
                branchLabel.lineBreakMode = .byTruncatingMiddle
                branchLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                meta.addArrangedSubview(branchLabel)
            }

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            meta.addArrangedSubview(spacer)

            for (raw, url) in urls.prefix(3) {
                let button = KanbanPRLinkButton(label: KanbanTicket.shortPRLabel(for: raw), url: url)
                button.onOpen = { [weak self] target in self?.onOpenURL?(target) }
                prButtons.append(button)
                meta.addArrangedSubview(button)
            }

            stack.addArrangedSubview(meta)
            meta.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(ticket.title)
        toolTip = [ticket.title, ticket.progress, ticket.error, ticket.displayProjectName]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: "\n")
    }

    required init?(coder: NSCoder) { nil }

    private func updateBorder() {
        let color: NSColor
        if ticket.hasAttentionState {
            color = WorkspaceTheme.attention
        } else if hovered {
            color = WorkspaceTheme.accent
        } else {
            color = WorkspaceTheme.border
        }
        WorkspaceTheme.setBorder(self, color: color)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        )
        trackingArea = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if prButtons.contains(where: { !$0.isHidden && $0.frame.contains($0.superview?.convert(point, from: self) ?? .zero) }) {
            super.mouseDown(with: event)
            return
        }
        mouseDownPoint = point
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = mouseDownPoint, !didDrag else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= 5 else { return }
        didDrag = true

        let pb = NSPasteboardItem()
        pb.setString(ticket.id.uuidString, forType: Self.dragPasteboardType)
        let dragItem = NSDraggingItem(pasteboardWriter: pb)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            let image = NSImage(size: bounds.size)
            image.addRepresentation(rep)
            dragItem.setDraggingFrame(bounds, contents: image)
        } else {
            dragItem.setDraggingFrame(bounds, contents: nil)
        }
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil; didDrag = false }
        guard mouseDownPoint != nil, !didDrag else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onEdit?(ticket)
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance

        for status in KanbanStatus.allCases where status != ticket.status {
            let item = menu.addItem(withTitle: status.title, action: #selector(moveToStatus(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = status.rawValue
        }

        let validURLs = ticket.effectivePRURLs.compactMap(KanbanTicket.validWebURL)
        if !validURLs.isEmpty {
            menu.addItem(.separator())
            for url in validURLs {
                let item = menu.addItem(withTitle: "Open \(KanbanTicket.shortPRLabel(for: url.absoluteString))", action: #selector(openPR(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = url
            }
        }

        menu.addItem(.separator())
        let edit = menu.addItem(withTitle: "Edit…", action: #selector(editTicket), keyEquivalent: "")
        edit.target = self
        let delete = menu.addItem(withTitle: "Delete", action: #selector(deleteTicket), keyEquivalent: "")
        delete.target = self
        return menu
    }

    @objc private func moveToStatus(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let status = KanbanStatus(rawValue: raw) else { return }
        onMove?(ticket.id, status)
    }

    @objc private func openPR(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onOpenURL?(url) }
    }

    @objc private func editTicket() { onEdit?(ticket) }
    @objc private func deleteTicket() { onDelete?(ticket.id) }
}

private final class KanbanPRLinkButton: NSButton {
    let url: URL
    var onOpen: ((URL) -> Void)?
    private var hovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(label: String, url: URL) {
        self.url = url
        super.init(frame: .zero)
        title = label
        isBordered = false
        setButtonType(.momentaryPushIn)
        font = WorkspaceTheme.mono(10.5, weight: .medium)
        toolTip = url.absoluteString
        setAccessibilityLabel("\(label) \(url.absoluteString)")
        target = self
        action = #selector(openLink)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [.font: font ?? WorkspaceTheme.mono(10.5, weight: .medium)])
        return NSSize(width: ceil(size.width) + 22, height: 20)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        (hovered ? WorkspaceTheme.selected.blended(withFraction: 0.2, of: WorkspaceTheme.accent) ?? WorkspaceTheme.selected : WorkspaceTheme.selected).setFill()
        path.fill()
        WorkspaceTheme.border.setStroke()
        path.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.mono(10.5, weight: .medium),
            .foregroundColor: WorkspaceTheme.accent,
        ]
        let text = title as NSString
        let textSize = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: 6, y: (bounds.height - textSize.height) / 2), withAttributes: attributes)

        if let icon = WorkspaceTheme.symbol("arrow.up.right", size: 9, weight: .semibold, color: WorkspaceTheme.accent) {
            icon.draw(in: NSRect(
                x: bounds.width - icon.size.width - 5,
                y: ((bounds.height - icon.size.height) / 2).rounded(),
                width: icon.size.width,
                height: icon.size.height
            ))
        }
    }

    @objc private func openLink() {
        onOpen?(url)
    }
}
