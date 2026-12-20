import AppUI
import RemoteSSH
import AppKit

public enum KanbanNavigationDirection {
    case up, down, left, right
}

public final class KanbanCardView: NSView, NSDraggingSource {
    public static let dragPasteboardType = NSPasteboard.PasteboardType("com.agentdouble.termia.kanban-ticket")

    public let ticket: KanbanTicket
    public let projectColor: KanbanProjectColor?
    public let projectColorKey: String?
    public let customProjectColor: KanbanProjectColor?
    public let positionInColumn: Int
    public let columnCount: Int
    public var onEdit: ((KanbanTicket) -> Void)?
    public var onReply: ((KanbanTicket) -> Void)?
    public var onInspectActivity: ((KanbanTicket) -> Void)?
    public var onTogglePause: ((UUID, Bool) -> Void)?
    public var onResume: ((UUID) -> Void)?
    public var onMove: ((UUID, KanbanStatus) -> Void)?
    public var onReorder: ((UUID, Int) -> Void)?
    public var onDelete: ((UUID) -> Void)?
    public var onOpenURL: ((URL) -> Void)?
    public var onNavigate: ((UUID, KanbanNavigationDirection) -> Void)?
    public var onKeyboardMove: ((UUID, KanbanNavigationDirection) -> Void)?
    public var onNewTask: ((KanbanStatus) -> Void)?
    public var onSelectProjectColor: ((String, KanbanProjectColor?) -> Void)?

    private var hovered = false { didSet { updateBorder() } }
    private var isFocused = false { didSet { updateBorder() } }
    private var trackingArea: NSTrackingArea?
    private var mouseDownPoint: NSPoint?
    private var didDrag = false
    public private(set) var projectAccentBar: NSView?
    public private(set) var prButtons: [NSButton] = []
    public private(set) var pauseButton: NSButton?
    public private(set) var resumeButton: NSButton?
    public private(set) var replyButton: NSButton?
    private weak var progressLabelView: NSView?

    public init(
        ticket: KanbanTicket,
        showProject: Bool,
        projectColor: KanbanProjectColor? = nil,
        projectColorKey: String? = nil,
        customProjectColor: KanbanProjectColor? = nil,
        positionInColumn: Int = 0,
        columnCount: Int = 1
    ) {
        self.ticket = ticket
        self.projectColor = projectColor
        self.projectColorKey = projectColorKey
        self.customProjectColor = customProjectColor
        self.positionInColumn = positionInColumn
        self.columnCount = columnCount
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let cardFill = projectColor.map { ticket.paused ? $0.pausedCardFill : $0.cardFill } ?? WorkspaceTheme.sidebar
        WorkspaceTheme.fill(self, color: cardFill)
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        updateBorder()

        if let projectColor {
            let accentBar = NSView()
            accentBar.translatesAutoresizingMaskIntoConstraints = false
            WorkspaceTheme.fill(accentBar, color: ticket.paused ? projectColor.pausedAccent : projectColor.accent)
            addSubview(accentBar)
            NSLayoutConstraint.activate([
                accentBar.leadingAnchor.constraint(equalTo: leadingAnchor),
                accentBar.topAnchor.constraint(equalTo: topAnchor),
                accentBar.bottomAnchor.constraint(equalTo: bottomAnchor),
                accentBar.widthAnchor.constraint(equalToConstant: 3.5),
            ])
            projectAccentBar = accentBar
        }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let stackTrailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        stackTrailing.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: projectColor != nil ? 12 : 10),
            stackTrailing,
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
        ])

        // Row 1: Request text (+ optional attention indicator)
        let requestText = ticket.requestText
        let requestLabel = WorkspaceTheme.label(
            requestText,
            size: 13,
            color: ticket.paused ? WorkspaceTheme.muted : WorkspaceTheme.text,
            weight: .medium
        )
        requestLabel.maximumNumberOfLines = 3
        requestLabel.lineBreakMode = .byTruncatingTail
        requestLabel.usesSingleLineMode = false
        requestLabel.cell?.wraps = true
        requestLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        if ticket.hasAttentionState {
            let header = NSStackView()
            header.orientation = .horizontal
            header.alignment = .top
            header.spacing = 6
            requestLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let mark = NSImageView()
            let symbol = WorkspaceTheme.symbol("exclamationmark.circle", size: 13, weight: .semibold, color: WorkspaceTheme.attention)
            symbol?.accessibilityDescription = "Needs attention"
            mark.image = symbol
            mark.setAccessibilityLabel("Needs attention")
            mark.setContentHuggingPriority(.required, for: .horizontal)
            mark.setContentCompressionResistancePriority(.required, for: .horizontal)
            header.addArrangedSubview(requestLabel)
            header.addArrangedSubview(mark)
            stack.addArrangedSubview(header)
            header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else {
            stack.addArrangedSubview(requestLabel)
            requestLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // Row 2: Live progress, error, or latest user reply preview (only when present)
        if let error = ticket.error, !error.isEmpty {
            let errorLabel = WorkspaceTheme.label(error, size: 11.5, color: WorkspaceTheme.attention, weight: .medium)
            errorLabel.maximumNumberOfLines = 2
            errorLabel.lineBreakMode = .byTruncatingTail
            errorLabel.usesSingleLineMode = false
            errorLabel.cell?.wraps = true
            errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(errorLabel)
            errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else if let progress = ticket.progress, !progress.isEmpty {
            let color = ticket.paused
                ? WorkspaceTheme.muted
                : ((ticket.status == .inProgress || ticket.status == .merge) ? WorkspaceTheme.accent : WorkspaceTheme.muted)
            let progressLabel = WorkspaceTheme.label(progress, size: 11.5, color: color, weight: .regular)
            progressLabel.maximumNumberOfLines = 2
            progressLabel.lineBreakMode = .byTruncatingTail
            progressLabel.usesSingleLineMode = false
            progressLabel.cell?.wraps = true
            progressLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            if ticket.jobID != nil {
                progressLabel.toolTip = "\(progress)\nCliquer pour voir l’activité des agents"
                progressLabelView = progressLabel
            }
            stack.addArrangedSubview(progressLabel)
            progressLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else if ticket.paused {
            let pausedLabel = WorkspaceTheme.label(
                ticket.status == .merge ? "En pause · Fusion" : "En pause",
                size: 11.5,
                color: WorkspaceTheme.muted,
                weight: .regular
            )
            pausedLabel.maximumNumberOfLines = 1
            pausedLabel.lineBreakMode = .byTruncatingTail
            pausedLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            if ticket.jobID != nil {
                pausedLabel.toolTip = "En pause\nCliquer pour voir l’activité des agents"
                progressLabelView = pausedLabel
            }
            stack.addArrangedSubview(pausedLabel)
            pausedLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else if let latestReply = ticket.replies.last {
            let replyPreview = WorkspaceTheme.label("↳ \(latestReply.text)", size: 11.5, color: WorkspaceTheme.accent, weight: .regular)
            replyPreview.maximumNumberOfLines = 2
            replyPreview.lineBreakMode = .byTruncatingTail
            replyPreview.usesSingleLineMode = false
            replyPreview.cell?.wraps = true
            replyPreview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(replyPreview)
            replyPreview.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // Row 3 (optional): Clickable PR link chips on dedicated compact row(s) so long cards
        // never crush the project label or inflate column minimum widths.
        let urls = ticket.effectivePRURLs.compactMap { raw -> (String, URL)? in
            guard let url = KanbanTicket.validWebURL(raw) else { return nil }
            return (raw, url)
        }
        let limitedURLs = Array(urls.prefix(3))
        if !limitedURLs.isEmpty {
            var idx = 0
            while idx < limitedURLs.count {
                let slice = limitedURLs[idx..<min(idx + 2, limitedURLs.count)]
                let prRow = NSStackView()
                prRow.orientation = .horizontal
                prRow.alignment = .centerY
                prRow.spacing = 5
                for (raw, url) in slice {
                    let button = KanbanPRLinkButton(label: KanbanTicket.shortPRLabel(for: raw), url: url)
                    button.onOpen = { [weak self] target in self?.onOpenURL?(target) }
                    prButtons.append(button)
                    prRow.addArrangedSubview(button)
                }
                stack.addArrangedSubview(prRow)
                idx += 2
            }
        }

        // Row 4: Compact metadata (project name or branch + Pause / Reply controls)
        let projectText = showProject ? ticket.displayProjectName : nil
        let branchText = limitedURLs.isEmpty ? ticket.branch : nil
        let urgentReply = ticket.canSendFeedback && ticket.hasAttentionState

        let meta = NSStackView()
        meta.orientation = .horizontal
        meta.alignment = .centerY
        meta.spacing = 6

        if let projectText {
            let labelColor = projectColor.map { ticket.paused ? WorkspaceTheme.muted : $0.label } ?? WorkspaceTheme.muted
            let projectLabel = WorkspaceTheme.label(projectText, size: 11, color: labelColor, weight: .medium)
            projectLabel.lineBreakMode = .byTruncatingTail
            projectLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            meta.addArrangedSubview(projectLabel)
        } else if let branchText {
            let branchLabel = WorkspaceTheme.label(branchText, size: 11, color: WorkspaceTheme.muted, weight: .regular)
            branchLabel.font = WorkspaceTheme.mono(11, weight: .regular)
            branchLabel.lineBreakMode = .byTruncatingMiddle
            branchLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            meta.addArrangedSubview(branchLabel)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        meta.addArrangedSubview(spacer)

        let showResumeBlocked = ticket.canResumeBlocked
        if showResumeBlocked {
            let button = KanbanResumeButton()
            button.setAccessibilityIdentifier("kanban.card.resume.\(ticket.id.uuidString)")
            button.onResume = { [weak self] in
                guard let self else { return }
                self.onResume?(self.ticket.id)
            }
            resumeButton = button
            meta.addArrangedSubview(button)
        } else if ticket.supportsCardPause {
            let button = KanbanPauseButton(paused: ticket.paused)
            button.setAccessibilityIdentifier("kanban.card.pause.\(ticket.id.uuidString)")
            button.onToggle = { [weak self] in
                guard let self else { return }
                self.onTogglePause?(self.ticket.id, !self.ticket.paused)
            }
            pauseButton = button
            meta.addArrangedSubview(button)
        }

        let compactReply = showResumeBlocked || (!urgentReply && ticket.supportsCardPause && (projectText?.count ?? 0) > 12)
        let replyTitle: String
        let replyLabel: String
        if urgentReply {
            replyTitle = showResumeBlocked ? "" : "Reply"
            replyLabel = "Reply to agent"
        } else if ticket.status == .review && ticket.jobID != nil {
            if compactReply {
                replyTitle = ticket.replies.isEmpty ? "" : "\(ticket.replies.count)"
            } else {
                replyTitle = ticket.replies.isEmpty ? "Reply" : "Reply · \(ticket.replies.count)"
            }
            replyLabel = "Request changes"
        } else if !ticket.replies.isEmpty {
            replyTitle = compactReply ? "\(ticket.replies.count)" : "Reply · \(ticket.replies.count)"
            replyLabel = "Reply (\(ticket.replies.count))"
        } else {
            replyTitle = compactReply ? "" : "Reply"
            replyLabel = "Reply"
        }

        let button = KanbanReplyButton(
            title: replyTitle,
            accessibilityLabel: replyLabel,
            style: urgentReply ? .attention : (ticket.replies.isEmpty ? .subtle : .accent)
        )
        button.setAccessibilityIdentifier("kanban.card.reply.\(ticket.id.uuidString)")
        button.onReply = { [weak self] in
            guard let self else { return }
            (self.onReply ?? self.onEdit)?(self.ticket)
        }
        replyButton = button
        meta.addArrangedSubview(button)

        stack.addArrangedSubview(meta)
        meta.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityRoleDescription("Kanban task")
        setAccessibilityLabel(requestText)
        setAccessibilityValue(Self.accessibilitySummary(for: ticket, showProject: showProject))
        setAccessibilityHelp("Press Space or Return to edit. Use Arrow keys to navigate, Option with Arrow keys to move.")
        setAccessibilityIdentifier("kanban.card.\(ticket.id.uuidString)")

        toolTip = ([requestText, ticket.progress, ticket.error]
            + ticket.replies.map { "↳ \($0.text)" }
            + [ticket.displayProjectName, ticket.branch])
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: "\n")
    }

    public required init?(coder: NSCoder) { nil }

    public static func accessibilitySummary(for ticket: KanbanTicket, showProject: Bool) -> String {
        var parts: [String] = [ticket.status.title]
        if ticket.paused {
            parts.append("Paused")
        }
        if let error = ticket.error, !error.isEmpty {
            parts.append("Needs attention: \(error)")
        } else if ticket.needsAttention {
            parts.append("Needs attention")
        } else if let progress = ticket.progress, !progress.isEmpty {
            parts.append("Progress: \(progress)")
        }
        if !ticket.replies.isEmpty {
            let count = ticket.replies.count
            parts.append("\(count) \(count == 1 ? "reply" : "replies")")
        }
        if showProject, let project = ticket.displayProjectName, !project.isEmpty {
            parts.append("Project: \(project)")
        }
        if let branch = ticket.branch, !branch.isEmpty {
            parts.append("Branch: \(branch)")
        }
        let prLabels = ticket.effectivePRURLs.compactMap { raw -> String? in
            guard KanbanTicket.validWebURL(raw) != nil else { return nil }
            return KanbanTicket.shortPRLabel(for: raw)
        }
        if !prLabels.isEmpty {
            parts.append(prLabels.joined(separator: ", "))
        }
        return parts.joined(separator: ", ")
    }

    public override var acceptsFirstResponder: Bool { true }
    public override var canBecomeKeyView: Bool { true }
    public override var focusRingMaskBounds: NSRect { bounds }

    public override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
    }

    public override func becomeFirstResponder() -> Bool {
        isFocused = true
        scrollToVisible(bounds)
        return true
    }

    public override func resignFirstResponder() -> Bool {
        isFocused = false
        return true
    }

    private func updateBorder() {
        let color: NSColor
        let width: CGFloat
        if isFocused {
            color = WorkspaceTheme.spark
            width = 2
        } else if ticket.hasAttentionState {
            color = WorkspaceTheme.attention
            width = 1.5
        } else if hovered {
            color = projectColor?.accent ?? WorkspaceTheme.accent
            width = 1.25
        } else {
            color = projectColor?.cardBorder ?? WorkspaceTheme.border
            width = 1
        }
        layer?.borderWidth = width
        WorkspaceTheme.setBorder(self, color: color)
    }

    public override func updateTrackingAreas() {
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

    public override func mouseEntered(with event: NSEvent) { hovered = true }
    public override func mouseExited(with event: NSEvent) { hovered = false }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let actionButtons: [NSButton] = prButtons
            + (resumeButton.map { [$0] } ?? [])
            + (pauseButton.map { [$0] } ?? [])
            + (replyButton.map { [$0] } ?? [])
        if actionButtons.contains(where: { !$0.isHidden && $0.frame.contains($0.superview?.convert(point, from: self) ?? .zero) }) {
            super.mouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        mouseDownPoint = point
        didDrag = false
    }

    public override func mouseDragged(with event: NSEvent) {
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

    public override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil; didDrag = false }
        guard mouseDownPoint != nil, !didDrag else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            if ticket.jobID != nil,
               let progressView = progressLabelView,
               progressView.bounds.contains(progressView.convert(point, from: self)) {
                (onInspectActivity ?? onEdit)?(ticket)
            } else {
                onEdit?(ticket)
            }
        }
    }

    public override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49 {
            onEdit?(ticket)
            return
        }
        if modifiers == .control, event.keyCode == 36 || event.keyCode == 76 {
            _ = accessibilityPerformShowMenu()
            return
        }
        if let direction = Self.arrowDirection(for: event.keyCode) {
            if modifiers.isEmpty {
                onNavigate?(ticket.id, direction)
                return
            }
            if modifiers == .option {
                onKeyboardMove?(ticket.id, direction)
                return
            }
        }
        if modifiers == .command, event.keyCode == 51 || event.keyCode == 117 {
            onDelete?(ticket.id)
            return
        }
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "o",
           let firstURL = ticket.effectivePRURLs.compactMap(KanbanTicket.validWebURL).first {
            onOpenURL?(firstURL)
            return
        }
        if modifiers.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "n" {
            onNewTask?(ticket.status)
            return
        }
        super.keyDown(with: event)
    }

    private static func arrowDirection(for keyCode: UInt16) -> KanbanNavigationDirection? {
        switch keyCode {
        case 126: return .up
        case 125: return .down
        case 123: return .left
        case 124: return .right
        default: return nil
        }
    }

    public func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    public override func accessibilityPerformPress() -> Bool {
        onEdit?(ticket)
        return true
    }

    public override func accessibilityPerformShowMenu() -> Bool {
        let menu = makeContextMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self)
        return true
    }

    public override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions: [NSAccessibilityCustomAction] = []
        let replyActionTitle: String
        if ticket.canSendFeedback && ticket.hasAttentionState {
            replyActionTitle = "Reply to Agent"
        } else if ticket.status == .review && ticket.jobID != nil {
            replyActionTitle = "Request Changes"
        } else {
            replyActionTitle = "Reply"
        }
        actions.append(NSAccessibilityCustomAction(name: replyActionTitle) { [weak self] in
            guard let self else { return false }
            (self.onReply ?? self.onEdit)?(self.ticket)
            return true
        })
        if ticket.jobID != nil {
            actions.append(NSAccessibilityCustomAction(name: "Agent Activity") { [weak self] in
                guard let self else { return false }
                (self.onInspectActivity ?? self.onEdit)?(self.ticket)
                return true
            })
        }
        if ticket.canResumeBlocked {
            actions.append(NSAccessibilityCustomAction(name: "Reprendre la tâche") { [weak self] in
                guard let self else { return false }
                self.onResume?(self.ticket.id)
                return true
            })
        } else if ticket.supportsCardPause {
            actions.append(NSAccessibilityCustomAction(name: ticket.paused ? "Resume Task" : "Pause Task") { [weak self] in
                guard let self else { return false }
                self.onTogglePause?(self.ticket.id, !self.ticket.paused)
                return true
            })
        }
        actions.append(
            NSAccessibilityCustomAction(name: "Edit Task") { [weak self] in
                guard let self else { return false }
                self.onEdit?(self.ticket)
                return true
            }
        )
        for status in KanbanStatus.allCases where status != ticket.status {
            actions.append(NSAccessibilityCustomAction(name: "Move to \(status.title)") { [weak self] in
                guard let self else { return false }
                self.onMove?(self.ticket.id, status)
                return true
            })
        }
        if positionInColumn > 0 {
            let target = positionInColumn - 1
            actions.append(NSAccessibilityCustomAction(name: "Move Up") { [weak self] in
                guard let self else { return false }
                self.onReorder?(self.ticket.id, target)
                return true
            })
        }
        if positionInColumn + 1 < columnCount {
            let target = positionInColumn + 1
            actions.append(NSAccessibilityCustomAction(name: "Move Down") { [weak self] in
                guard let self else { return false }
                self.onReorder?(self.ticket.id, target)
                return true
            })
        }
        for url in ticket.effectivePRURLs.compactMap(KanbanTicket.validWebURL) {
            let label = KanbanTicket.shortPRLabel(for: url.absoluteString)
            actions.append(NSAccessibilityCustomAction(name: "Open \(label)") { [weak self] in
                self?.onOpenURL?(url)
                return true
            })
        }
        actions.append(NSAccessibilityCustomAction(name: "Delete Task") { [weak self] in
            guard let self else { return false }
            self.onDelete?(self.ticket.id)
            return true
        })
        return actions
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        makeContextMenu()
    }

    public func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance

        let replyTitle: String
        if ticket.canSendFeedback && ticket.hasAttentionState {
            replyTitle = "Reply to Agent…"
        } else if ticket.status == .review && ticket.jobID != nil {
            replyTitle = "Request Changes…"
        } else {
            replyTitle = "Reply…"
        }
        let replyItem = menu.addItem(withTitle: replyTitle, action: #selector(replyToTicket), keyEquivalent: "")
        replyItem.target = self
        if ticket.jobID != nil {
            let activityItem = menu.addItem(withTitle: "Activité des agents…", action: #selector(inspectAgentActivity), keyEquivalent: "")
            activityItem.target = self
        }
        if ticket.canResumeBlocked {
            let resumeItem = menu.addItem(
                withTitle: "Reprendre la tâche",
                action: #selector(resumeBlockedTask),
                keyEquivalent: ""
            )
            resumeItem.target = self
        } else if ticket.supportsCardPause {
            let pauseItem = menu.addItem(
                withTitle: ticket.paused ? "Reprendre la tâche" : "Mettre en pause",
                action: #selector(togglePause),
                keyEquivalent: ""
            )
            pauseItem.target = self
        }
        menu.addItem(.separator())

        for status in KanbanStatus.allCases where status != ticket.status {
            let item = menu.addItem(withTitle: "Move to \(status.title)", action: #selector(moveToStatus(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = status.rawValue
        }

        if positionInColumn > 0 || positionInColumn + 1 < columnCount {
            menu.addItem(.separator())
            if positionInColumn > 0 {
                let up = menu.addItem(withTitle: "Move Up", action: #selector(reorderUp), keyEquivalent: "")
                up.target = self
            }
            if positionInColumn + 1 < columnCount {
                let down = menu.addItem(withTitle: "Move Down", action: #selector(reorderDown), keyEquivalent: "")
                down.target = self
            }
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
        if projectColorKey != nil {
            let colorMenuItem = menu.addItem(withTitle: "Couleur du projet", action: nil, keyEquivalent: "")
            if let projectColor {
                colorMenuItem.image = projectColor.swatchImage(size: 10)
            }
            colorMenuItem.submenu = KanbanProjectColor.makeSelectionMenu(
                title: "Couleur du projet",
                selected: customProjectColor,
                target: self,
                action: #selector(selectProjectColor(_:)),
                representedObject: { $0?.rawValue }
            )
            menu.addItem(.separator())
        }
        let edit = menu.addItem(withTitle: "Edit…", action: #selector(editTicket), keyEquivalent: "")
        edit.target = self
        let delete = menu.addItem(withTitle: "Delete", action: #selector(deleteTicket), keyEquivalent: "")
        delete.target = self
        return menu
    }

    @objc private func selectProjectColor(_ sender: NSMenuItem) {
        guard let projectColorKey else { return }
        let selected = (sender.representedObject as? String).flatMap(KanbanProjectColor.init(rawValue:))
        onSelectProjectColor?(projectColorKey, selected)
    }

    @objc private func moveToStatus(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let status = KanbanStatus(rawValue: raw) else { return }
        onMove?(ticket.id, status)
    }

    @objc private func reorderUp() {
        guard positionInColumn > 0 else { return }
        onReorder?(ticket.id, positionInColumn - 1)
    }

    @objc private func reorderDown() {
        guard positionInColumn + 1 < columnCount else { return }
        onReorder?(ticket.id, positionInColumn + 1)
    }

    @objc private func openPR(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onOpenURL?(url) }
    }

    @objc private func replyToTicket() { (onReply ?? onEdit)?(ticket) }
    @objc private func inspectAgentActivity() { (onInspectActivity ?? onEdit)?(ticket) }
    @objc private func togglePause() { onTogglePause?(ticket.id, !ticket.paused) }
    @objc private func resumeBlockedTask() { onResume?(ticket.id) }
    @objc private func editTicket() { onEdit?(ticket) }
    @objc private func deleteTicket() { onDelete?(ticket.id) }
}

private final class KanbanPauseButton: NSButton {
    let isPausedState: Bool
    var onToggle: (() -> Void)?
    private var hovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(paused: Bool) {
        self.isPausedState = paused
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = paused ? "Reprendre cette tâche" : "Mettre cette tâche en pause (stoppe le pipeline)"
        setAccessibilityRole(.button)
        setAccessibilityLabel(paused ? "Resume task" : "Pause task")
        target = self
        action = #selector(triggerToggle)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 24, height: 22)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).fill()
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
        let focused = window?.firstResponder === self

        let fillColor: NSColor
        let borderColor: NSColor
        let foregroundColor: NSColor
        if isPausedState {
            fillColor = WorkspaceTheme.accent.withAlphaComponent(hovered ? 0.28 : 0.16)
            borderColor = focused ? WorkspaceTheme.spark : WorkspaceTheme.accent.withAlphaComponent(0.55)
            foregroundColor = WorkspaceTheme.accent
        } else {
            fillColor = hovered
                ? (WorkspaceTheme.selected.blended(withFraction: 0.2, of: WorkspaceTheme.accent) ?? WorkspaceTheme.selected)
                : WorkspaceTheme.selected
            borderColor = focused ? WorkspaceTheme.spark : WorkspaceTheme.border
            foregroundColor = hovered ? WorkspaceTheme.text : WorkspaceTheme.muted
        }

        fillColor.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = focused ? 1.5 : 1
        path.stroke()

        let symbolName = isPausedState ? "play.fill" : "pause.fill"
        if let icon = WorkspaceTheme.symbol(symbolName, size: 9.5, weight: .semibold, color: foregroundColor) {
            let xOffset: CGFloat = isPausedState ? 0.5 : 0
            icon.draw(in: NSRect(
                x: ((bounds.width - icon.size.width) / 2 + xOffset).rounded(),
                y: ((bounds.height - icon.size.height) / 2).rounded(),
                width: icon.size.width,
                height: icon.size.height
            ))
        }
    }

    @objc private func triggerToggle() {
        onToggle?()
    }
}

private final class KanbanResumeButton: NSButton {
    var onResume: (() -> Void)?
    private var hovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        title = "Reprendre"
        isBordered = false
        setButtonType(.momentaryPushIn)
        font = WorkspaceTheme.ui(11, weight: .semibold)
        toolTip = "Reprendre cette tâche bloquée"
        setAccessibilityRole(.button)
        setAccessibilityLabel("Reprendre")
        target = self
        action = #selector(triggerResume)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [.font: font ?? WorkspaceTheme.ui(11, weight: .semibold)])
        return NSSize(width: ceil(size.width) + 24, height: 22)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).fill()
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
        let focused = window?.firstResponder === self

        let fillColor = WorkspaceTheme.accent.withAlphaComponent(hovered ? 0.28 : 0.16)
        let borderColor = focused ? WorkspaceTheme.spark : WorkspaceTheme.accent.withAlphaComponent(0.55)
        let foregroundColor = WorkspaceTheme.accent

        fillColor.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = focused ? 1.5 : 1
        path.stroke()

        if let icon = WorkspaceTheme.symbol("play.fill", size: 9, weight: .semibold, color: foregroundColor) {
            icon.draw(in: NSRect(
                x: 6,
                y: ((bounds.height - icon.size.height) / 2).rounded(),
                width: icon.size.width,
                height: icon.size.height
            ))
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.ui(11, weight: .semibold),
            .foregroundColor: foregroundColor,
        ]
        let text = title as NSString
        let textSize = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: bounds.width - textSize.width - 7, y: (bounds.height - textSize.height) / 2), withAttributes: attributes)
    }

    @objc private func triggerResume() {
        onResume?()
    }
}

private final class KanbanReplyButton: NSButton {
    enum Style {
        case subtle
        case accent
        case attention
    }

    let style: Style
    var onReply: (() -> Void)?
    private var hovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String = "Reply", accessibilityLabel: String = "Reply", style: Style = .subtle) {
        self.style = style
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryPushIn)
        font = WorkspaceTheme.ui(11, weight: style == .subtle ? .medium : .semibold)
        toolTip = accessibilityLabel
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel)
        target = self
        action = #selector(triggerReply)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        if title.isEmpty {
            return NSSize(width: 24, height: 22)
        }
        let size = (title as NSString).size(withAttributes: [.font: font ?? WorkspaceTheme.ui(11, weight: .semibold)])
        return NSSize(width: ceil(size.width) + 25, height: 22)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).fill()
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
        let focused = window?.firstResponder === self

        let fillColor: NSColor
        let borderColor: NSColor
        let foregroundColor: NSColor
        switch style {
        case .attention:
            fillColor = WorkspaceTheme.attention.withAlphaComponent(hovered ? 0.24 : 0.14)
            borderColor = focused ? WorkspaceTheme.spark : WorkspaceTheme.attention.withAlphaComponent(0.55)
            foregroundColor = WorkspaceTheme.attention
        case .accent:
            fillColor = WorkspaceTheme.accent.withAlphaComponent(hovered ? 0.22 : 0.13)
            borderColor = focused ? WorkspaceTheme.spark : WorkspaceTheme.accent.withAlphaComponent(0.45)
            foregroundColor = WorkspaceTheme.accent
        case .subtle:
            fillColor = hovered
                ? (WorkspaceTheme.selected.blended(withFraction: 0.2, of: WorkspaceTheme.accent) ?? WorkspaceTheme.selected)
                : WorkspaceTheme.selected
            borderColor = focused ? WorkspaceTheme.spark : WorkspaceTheme.border
            foregroundColor = hovered ? WorkspaceTheme.text : WorkspaceTheme.muted
        }

        fillColor.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = focused ? 1.5 : 1
        path.stroke()

        if let icon = WorkspaceTheme.symbol("arrowshape.turn.up.left.fill", size: 9.5, weight: .semibold, color: foregroundColor) {
            let iconX = title.isEmpty ? ((bounds.width - icon.size.width) / 2).rounded() : 6
            icon.draw(in: NSRect(
                x: iconX,
                y: ((bounds.height - icon.size.height) / 2).rounded(),
                width: icon.size.width,
                height: icon.size.height
            ))
        }

        if !title.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font ?? WorkspaceTheme.ui(11, weight: .semibold),
                .foregroundColor: foregroundColor,
            ]
            let text = title as NSString
            let textSize = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: bounds.width - textSize.width - 7, y: (bounds.height - textSize.height) / 2), withAttributes: attributes)
        }
    }

    @objc private func triggerReply() {
        onReply?()
    }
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
        font = WorkspaceTheme.mono(11, weight: .medium)
        toolTip = url.absoluteString
        setAccessibilityRole(.link)
        setAccessibilityLabel("Open \(label)")
        setAccessibilityHelp(url.absoluteString)
        target = self
        action = #selector(openLink)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [.font: font ?? WorkspaceTheme.mono(11, weight: .medium)])
        return NSSize(width: ceil(size.width) + 22, height: 22)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).fill()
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
        let focused = window?.firstResponder === self
        (focused ? WorkspaceTheme.spark : WorkspaceTheme.border).setStroke()
        path.lineWidth = focused ? 1.5 : 1
        path.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.mono(11, weight: .medium),
            .foregroundColor: WorkspaceTheme.accent,
        ]
        let text = title as NSString
        let textSize = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: 6, y: (bounds.height - textSize.height) / 2), withAttributes: attributes)

        if let icon = WorkspaceTheme.symbol("arrow.up.right", size: 9.5, weight: .semibold, color: WorkspaceTheme.accent) {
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
