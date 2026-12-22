import AppUI
import RemoteSSH
import AppKit

public final class KanbanAgentActivityView: NSView, NSTextViewDelegate {
    public let jobID: String
    public let prURLs: [String]
    public let store: KanbanAgentActivityStore
    public var onOpenURL: ((URL) -> Void)?
    public var onSnapshotLoaded: ((KanbanTaskActivitySnapshot) -> Void)?

    public private(set) var snapshot: KanbanTaskActivitySnapshot?
    public private(set) var selectedSourceID: String?
    public private(set) var isRawMode = false
    private var userSelectedSource = false
    private var lastRenderedKey = ""
    private var pollTimer: Timer?
    private var pollingRequested = false
    private let visibilityObserver = WindowVisibilityObserver()
    private let ioQueue = DispatchQueue(label: "Mimpli.KanbanActivity", qos: .userInitiated)
    private var loadGeneration = 0
    private var isLoading = false
    private var pendingReload = false
    private var pendingForceScrollBottom = false

    public var loadSnapshot: ((String, [String]) -> KanbanTaskActivitySnapshot)?
    public var loadSourceContent: ((KanbanActivitySource, KanbanTaskActivitySnapshot) -> KanbanParsedLog)?

    public var isPollingActive: Bool {
        pollTimer != nil
    }

    private let sidebarScroll = NSScrollView()
    private let sidebarContent = KanbanFlippedStackContainer()
    private let sidebarStack = NSStackView()
    private var sourceRows: [KanbanActivitySourceRow] = []

    private let detailHeader = NSView()
    private let detailTitleLabel = WorkspaceTheme.label("", size: 12.5, color: WorkspaceTheme.text, weight: .semibold)
    private let detailMetaLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted, weight: .regular)
    public let rawToggleButton = WorkspaceButton(symbol: "chevron.left.forwardslash.chevron.right", help: "Afficher le log brut", title: "Brut", symbolSize: 11)

    public let markdownView = KanbanMarkdownTextView()
    private let markdownScroll = NSScrollView()
    public let rawTextView = NSTextView()
    private let rawScroll = NSScrollView()

    public init(
        jobID: String,
        prURLs: [String] = [],
        sfHomeURL: URL? = nil,
        target: KanbanMachineTarget = .local,
        remoteBridge: RemoteKanbanBridge = .shared,
        loadSnapshot: ((String, [String]) -> KanbanTaskActivitySnapshot)? = nil,
        loadSourceContent: ((KanbanActivitySource, KanbanTaskActivitySnapshot) -> KanbanParsedLog)? = nil
    ) {
        self.jobID = jobID
        self.prURLs = prURLs
        self.store = KanbanAgentActivityStore(sfHomeURL: sfHomeURL, target: target, remoteBridge: remoteBridge)
        self.loadSnapshot = loadSnapshot
        self.loadSourceContent = loadSourceContent
        super.init(frame: .zero)
        visibilityObserver.onVisibilityChanged = { [weak self] isVisible in
            self?.handleWindowVisibilityChanged(isVisible)
        }
        setupUI()
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        visibilityObserver.detach()
        stopPolling()
    }

    private func setupUI() {
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        setAccessibilityIdentifier("kanban.sheet.activity")

        // Left sidebar listing Journal + all agent / unblocker / merge / check logs
        sidebarStack.orientation = .vertical
        sidebarStack.alignment = .leading
        sidebarStack.spacing = 4
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false

        sidebarContent.translatesAutoresizingMaskIntoConstraints = false
        sidebarContent.addSubview(sidebarStack)
        NSLayoutConstraint.activate([
            sidebarStack.leadingAnchor.constraint(equalTo: sidebarContent.leadingAnchor, constant: 8),
            sidebarStack.trailingAnchor.constraint(equalTo: sidebarContent.trailingAnchor, constant: -8),
            sidebarStack.topAnchor.constraint(equalTo: sidebarContent.topAnchor, constant: 8),
            sidebarStack.bottomAnchor.constraint(equalTo: sidebarContent.bottomAnchor, constant: -8),
        ])

        sidebarScroll.drawsBackground = false
        sidebarScroll.hasVerticalScroller = true
        sidebarScroll.autohidesScrollers = true
        sidebarScroll.borderType = .noBorder
        sidebarScroll.documentView = sidebarContent
        sidebarScroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sidebarScroll)

        let sidebarClip = sidebarScroll.contentView
        NSLayoutConstraint.activate([
            sidebarContent.leadingAnchor.constraint(equalTo: sidebarClip.leadingAnchor),
            sidebarContent.trailingAnchor.constraint(equalTo: sidebarClip.trailingAnchor),
            sidebarContent.topAnchor.constraint(equalTo: sidebarClip.topAnchor),
            sidebarContent.widthAnchor.constraint(equalTo: sidebarClip.widthAnchor),
        ])

        let verticalDivider = NSView()
        WorkspaceTheme.fill(verticalDivider, color: WorkspaceTheme.border)
        verticalDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(verticalDivider)

        // Right detail pane
        let rightPane = NSView()
        rightPane.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rightPane)

        detailHeader.translatesAutoresizingMaskIntoConstraints = false
        rightPane.addSubview(detailHeader)

        let headerDivider = NSView()
        WorkspaceTheme.fill(headerDivider, color: WorkspaceTheme.border)
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        detailHeader.addSubview(headerDivider)

        detailTitleLabel.lineBreakMode = .byTruncatingTail
        detailTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailMetaLabel.lineBreakMode = .byTruncatingTail
        detailMetaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        rawToggleButton.setAccessibilityIdentifier("kanban.sheet.activity.rawToggle")
        rawToggleButton.target = self
        rawToggleButton.action = #selector(toggleRawMode)
        rawToggleButton.setContentHuggingPriority(.required, for: .horizontal)
        rawToggleButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerStack = NSStackView(views: [detailTitleLabel, detailMetaLabel, NSView(), rawToggleButton])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 8
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        detailHeader.addSubview(headerStack)

        NSLayoutConstraint.activate([
            headerStack.leadingAnchor.constraint(equalTo: detailHeader.leadingAnchor, constant: 12),
            headerStack.trailingAnchor.constraint(equalTo: detailHeader.trailingAnchor, constant: -10),
            headerStack.centerYAnchor.constraint(equalTo: detailHeader.centerYAnchor),

            headerDivider.leadingAnchor.constraint(equalTo: detailHeader.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: detailHeader.trailingAnchor),
            headerDivider.bottomAnchor.constraint(equalTo: detailHeader.bottomAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),
        ])

        // Markdown reader
        markdownScroll.drawsBackground = false
        markdownScroll.hasVerticalScroller = true
        markdownScroll.autohidesScrollers = true
        markdownScroll.borderType = .noBorder
        markdownScroll.translatesAutoresizingMaskIntoConstraints = false

        markdownView.isEditable = false
        markdownView.isSelectable = true
        markdownView.isRichText = true
        markdownView.importsGraphics = false
        markdownView.drawsBackground = false
        markdownView.textContainerInset = NSSize(width: 14, height: 10)
        markdownView.textContainer?.lineFragmentPadding = 0
        markdownView.isVerticallyResizable = true
        markdownView.isHorizontallyResizable = false
        markdownView.autoresizingMask = [.width]
        markdownView.minSize = NSSize(width: 0, height: 120)
        markdownView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        markdownView.textContainer?.widthTracksTextView = true
        markdownView.linkTextAttributes = [
            .foregroundColor: WorkspaceTheme.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        markdownView.delegate = self
        markdownView.setAccessibilityLabel("Activité de l’agent")
        markdownView.setAccessibilityIdentifier("kanban.sheet.activity.markdown")
        markdownScroll.documentView = markdownView
        rightPane.addSubview(markdownScroll)

        // Raw log reader
        rawScroll.drawsBackground = false
        rawScroll.hasVerticalScroller = true
        rawScroll.autohidesScrollers = true
        rawScroll.borderType = .noBorder
        rawScroll.isHidden = true
        rawScroll.translatesAutoresizingMaskIntoConstraints = false

        rawTextView.isEditable = false
        rawTextView.isSelectable = true
        rawTextView.isRichText = false
        rawTextView.importsGraphics = false
        rawTextView.drawsBackground = false
        rawTextView.font = WorkspaceTheme.mono(11.5)
        rawTextView.textColor = WorkspaceTheme.text
        rawTextView.textContainerInset = NSSize(width: 12, height: 10)
        rawTextView.textContainer?.lineFragmentPadding = 0
        rawTextView.isVerticallyResizable = true
        rawTextView.isHorizontallyResizable = false
        rawTextView.autoresizingMask = [.width]
        rawTextView.minSize = NSSize(width: 0, height: 120)
        rawTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        rawTextView.textContainer?.widthTracksTextView = true
        rawTextView.setAccessibilityLabel("Log brut de l’agent")
        rawTextView.setAccessibilityIdentifier("kanban.sheet.activity.raw")
        rawScroll.documentView = rawTextView
        rightPane.addSubview(rawScroll)

        NSLayoutConstraint.activate([
            sidebarScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebarScroll.topAnchor.constraint(equalTo: topAnchor),
            sidebarScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebarScroll.widthAnchor.constraint(equalToConstant: 218),

            verticalDivider.leadingAnchor.constraint(equalTo: sidebarScroll.trailingAnchor),
            verticalDivider.topAnchor.constraint(equalTo: topAnchor),
            verticalDivider.bottomAnchor.constraint(equalTo: bottomAnchor),
            verticalDivider.widthAnchor.constraint(equalToConstant: 1),

            rightPane.leadingAnchor.constraint(equalTo: verticalDivider.trailingAnchor),
            rightPane.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightPane.topAnchor.constraint(equalTo: topAnchor),
            rightPane.bottomAnchor.constraint(equalTo: bottomAnchor),

            detailHeader.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor),
            detailHeader.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
            detailHeader.topAnchor.constraint(equalTo: rightPane.topAnchor),
            detailHeader.heightAnchor.constraint(equalToConstant: 36),

            markdownScroll.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor),
            markdownScroll.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
            markdownScroll.topAnchor.constraint(equalTo: detailHeader.bottomAnchor),
            markdownScroll.bottomAnchor.constraint(equalTo: rightPane.bottomAnchor),

            rawScroll.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor),
            rawScroll.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
            rawScroll.topAnchor.constraint(equalTo: detailHeader.bottomAnchor),
            rawScroll.bottomAnchor.constraint(equalTo: rightPane.bottomAnchor),
        ])
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        visibilityObserver.attach(to: window)
        reconcilePollTimer()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        reconcilePollTimer()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        if pollingRequested && window != nil && visibilityObserver.isVisible && !isHiddenOrHasHiddenAncestor {
            reloadAsync()
        }
        reconcilePollTimer()
    }

    public func startPolling() {
        pollingRequested = true
        if window != nil && visibilityObserver.isVisible && !isHiddenOrHasHiddenAncestor {
            reloadAsync()
        }
        reconcilePollTimer()
    }

    public func stopPolling() {
        pollingRequested = false
        invalidatePollTimer()
    }

    private var shouldRunPollTimer: Bool {
        guard pollingRequested,
              window != nil,
              visibilityObserver.isVisible,
              !isHiddenOrHasHiddenAncestor
        else {
            return false
        }
        guard let snapshot else { return true }
        return snapshot.isControllerLive || snapshot.hasLiveAgent
    }

    private func handleWindowVisibilityChanged(_ isVisible: Bool) {
        if isVisible {
            if pollingRequested && !isHiddenOrHasHiddenAncestor {
                reloadAsync()
            }
            reconcilePollTimer()
        } else {
            invalidatePollTimer()
        }
    }

    private func reconcilePollTimer() {
        if shouldRunPollTimer {
            guard pollTimer == nil else { return }
            let interval: TimeInterval = store.target.isRemote ? 2.5 : 1.0
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                self?.reloadAsync()
            }
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
        } else {
            invalidatePollTimer()
        }
    }

    private func invalidatePollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    public func reloadSynchronously() {
        loadGeneration += 1
        let snap = loadSnapshot?(jobID, prURLs) ?? store.loadSnapshot(jobID: jobID, prURLs: prURLs)
        let target = resolveSelectedSource(in: snap)
        let parsed = target.map { loadSourceContent?($0, snap) ?? store.loadSourceContent($0, snapshot: snap) }
        applyLoaded(snapshot: snap, selected: target, parsed: parsed, forceScrollBottom: lastRenderedKey.isEmpty)
        reconcilePollTimer()
    }

    public func selectSource(id: String) {
        loadGeneration += 1
        userSelectedSource = true
        selectedSourceID = id
        lastRenderedKey = ""
        reloadAsync(forceScrollBottom: true)
    }

    @objc public func toggleRawMode() {
        isRawMode.toggle()
        updateRawToggleAppearance()
        lastRenderedKey = ""
        guard let snap = snapshot, let target = resolveSelectedSource(in: snap) else {
            return
        }
        loadGeneration += 1
        let gen = loadGeneration
        let store = self.store
        let sourceContentLoader = self.loadSourceContent ?? { source, snapshot in
            store.loadSourceContent(source, snapshot: snapshot)
        }
        ioQueue.async { [weak self] in
            let parsed = sourceContentLoader(target, snap)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.applyLoaded(snapshot: snap, selected: target, parsed: parsed, forceScrollBottom: false)
                self.reconcilePollTimer()
            }
        }
    }

    public func reloadAsync(forceScrollBottom: Bool = false) {
        if isLoading {
            pendingReload = true
            pendingForceScrollBottom = pendingForceScrollBottom || forceScrollBottom
            return
        }
        startLoad(forceScrollBottom: forceScrollBottom)
    }

    private func startLoad(forceScrollBottom: Bool) {
        isLoading = true
        loadGeneration += 1
        let gen = loadGeneration
        let currentSelected = selectedSourceID
        let userChose = userSelectedSource
        let currentRaw = isRawMode
        let previousKey = lastRenderedKey
        let store = self.store
        let jobID = self.jobID
        let prURLs = self.prURLs
        let snapshotLoader = self.loadSnapshot ?? { jobID, prURLs in
            store.loadSnapshot(jobID: jobID, prURLs: prURLs)
        }
        let sourceContentLoader = self.loadSourceContent ?? { source, snapshot in
            store.loadSourceContent(source, snapshot: snapshot)
        }

        ioQueue.async { [weak self] in
            let snap = snapshotLoader(jobID, prURLs)
            let resolved = Self.pickSource(in: snap, currentID: currentSelected, userSelected: userChose)
            let key = "\(snap.fingerprint)|\(resolved?.id ?? "")|\(currentRaw ? 1 : 0)"
            if key == previousKey {
                DispatchQueue.main.async { [weak self] in
                    self?.finishLoad(
                        generation: gen,
                        snapshot: snap,
                        selected: resolved,
                        parsed: nil,
                        unchanged: true,
                        forceScrollBottom: forceScrollBottom,
                        previousKeyWasEmpty: previousKey.isEmpty
                    )
                }
                return
            }
            let parsed = resolved.map { sourceContentLoader($0, snap) }
            DispatchQueue.main.async { [weak self] in
                self?.finishLoad(
                    generation: gen,
                    snapshot: snap,
                    selected: resolved,
                    parsed: parsed,
                    unchanged: false,
                    forceScrollBottom: forceScrollBottom,
                    previousKeyWasEmpty: previousKey.isEmpty
                )
            }
        }
    }

    private func finishLoad(
        generation gen: Int,
        snapshot snap: KanbanTaskActivitySnapshot,
        selected resolved: KanbanActivitySource?,
        parsed: KanbanParsedLog?,
        unchanged: Bool,
        forceScrollBottom: Bool,
        previousKeyWasEmpty: Bool
    ) {
        isLoading = false
        if loadGeneration == gen {
            if unchanged {
                self.snapshot = snap
            } else {
                applyLoaded(
                    snapshot: snap,
                    selected: resolved,
                    parsed: parsed,
                    forceScrollBottom: forceScrollBottom || previousKeyWasEmpty
                )
            }
        }
        reconcilePollTimer()
        if pendingReload {
            let shouldScroll = pendingForceScrollBottom
            pendingReload = false
            pendingForceScrollBottom = false
            startLoad(forceScrollBottom: shouldScroll)
        }
    }

    private func resolveSelectedSource(in snap: KanbanTaskActivitySnapshot) -> KanbanActivitySource? {
        Self.pickSource(in: snap, currentID: selectedSourceID, userSelected: userSelectedSource)
    }

    private static func pickSource(
        in snap: KanbanTaskActivitySnapshot,
        currentID: String?,
        userSelected: Bool
    ) -> KanbanActivitySource? {
        if let currentID, let exact = snap.sources.first(where: { $0.id == currentID }) {
            if userSelected { return exact }
            // If user didn't pick manually and a newly active agent appeared, follow the live agent.
            if !exact.isLive, let live = snap.sources.first(where: { $0.isLive }) {
                return live
            }
            return exact
        }
        if let live = snap.sources.first(where: { $0.isLive }) {
            return live
        }
        if let latestAgent = snap.sources.first(where: { $0.kind != .timeline }) {
            return latestAgent
        }
        return snap.sources.first
    }

    private func applyLoaded(
        snapshot snap: KanbanTaskActivitySnapshot,
        selected target: KanbanActivitySource?,
        parsed: KanbanParsedLog?,
        forceScrollBottom: Bool
    ) {
        self.snapshot = snap
        self.selectedSourceID = target?.id
        self.lastRenderedKey = "\(snap.fingerprint)|\(target?.id ?? "")|\(isRawMode ? 1 : 0)"
        onSnapshotLoaded?(snap)

        rebuildSidebar(sources: snap.sources, selectedID: target?.id)

        let activeScroll = isRawMode ? rawScroll : markdownScroll
        let wasNearBottom = isScrolledNearBottom(activeScroll)

        if let target {
            detailTitleLabel.stringValue = target.title
            var metaParts: [String] = []
            if let model = parsed?.model, !model.isEmpty { metaParts.append(model) }
            if let badge = parsed?.statusBadge, !badge.isEmpty { metaParts.append(badge) }
            else if !target.subtitle.isEmpty { metaParts.append(target.subtitle) }
            detailMetaLabel.stringValue = metaParts.joined(separator: " · ")
            detailMetaLabel.textColor = target.isLive ? WorkspaceTheme.accent : WorkspaceTheme.muted
            rawToggleButton.isHidden = (target.kind == .timeline)
        } else {
            detailTitleLabel.stringValue = "Activité"
            detailMetaLabel.stringValue = ""
            rawToggleButton.isHidden = true
        }
        updateRawToggleAppearance()

        let effectiveRaw = isRawMode && target?.kind != .timeline
        markdownScroll.isHidden = effectiveRaw
        rawScroll.isHidden = !effectiveRaw

        if effectiveRaw {
            let text = parsed?.rawText ?? ""
            rawTextView.font = WorkspaceTheme.mono(11.5)
            rawTextView.textColor = WorkspaceTheme.text
            rawTextView.string = text
            if forceScrollBottom || (wasNearBottom && target?.isLive == true) {
                rawTextView.scrollToEndOfDocument(nil)
            }
        } else {
            let md = parsed?.markdown ?? "_Aucune activité enregistrée._"
            let style = KanbanMarkdownRenderer.Style(baseFontSize: 12.5, treatFirstLineAsTitle: false, textColor: WorkspaceTheme.text)
            let rendered = KanbanMarkdownRenderer.render(md, style: style)
            markdownView.textStorage?.setAttributedString(rendered)
            markdownView.needsDisplay = true
            if forceScrollBottom && target?.kind != .timeline {
                markdownView.scrollToEndOfDocument(nil)
            } else if wasNearBottom && target?.isLive == true {
                markdownView.scrollToEndOfDocument(nil)
            }
        }
    }

    private func updateRawToggleAppearance() {
        rawToggleButton.title = isRawMode ? "Lisible" : "Brut"
        rawToggleButton.symbolName = isRawMode ? "text.alignleft" : "chevron.left.forwardslash.chevron.right"
        rawToggleButton.emphasized = isRawMode
        rawToggleButton.toolTip = isRawMode ? "Revenir à la vue lisible" : "Afficher le log brut"
    }

    private func rebuildSidebar(sources: [KanbanActivitySource], selectedID: String?) {
        for view in sidebarStack.arrangedSubviews {
            sidebarStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        sourceRows.removeAll(keepingCapacity: true)

        for source in sources {
            let row = KanbanActivitySourceRow(source: source, selected: source.id == selectedID)
            row.onSelect = { [weak self] id in
                self?.selectSource(id: id)
            }
            sidebarStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
            sourceRows.append(row)
        }
    }

    private func isScrolledNearBottom(_ scrollView: NSScrollView) -> Bool {
        guard let docView = scrollView.documentView else { return true }
        let visibleMaxY = scrollView.contentView.bounds.maxY
        let docHeight = docView.bounds.height
        return docHeight <= scrollView.contentView.bounds.height + 8 || (docHeight - visibleMaxY) <= 44
    }

    public func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let raw = (link as? URL)?.absoluteString ?? (link as? String) ?? ""
        if let url = KanbanTicket.validWebURL(raw) {
            onOpenURL?(url)
            return true
        }
        return false
    }

    public var sourceTitles: [String] {
        sourceRows.map(\.source.title)
    }
}

private final class KanbanFlippedStackContainer: NSView {
    override var isFlipped: Bool { true }
}

private final class KanbanActivitySourceRow: NSView {
    let source: KanbanActivitySource
    let isSelected: Bool
    var onSelect: ((String) -> Void)?
    private var hovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(source: KanbanActivitySource, selected: Bool) {
        self.source = source
        self.isSelected = selected
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 6

        let titlePrefix = source.isLive ? "● " : ""
        let titleLabel = WorkspaceTheme.label(
            "\(titlePrefix)\(source.title)",
            size: 12,
            color: selected ? WorkspaceTheme.accent : WorkspaceTheme.text,
            weight: selected || source.isLive ? .semibold : .medium
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let subLabel = WorkspaceTheme.label(
            source.subtitle,
            size: 10.5,
            color: source.isLive ? WorkspaceTheme.accent : WorkspaceTheme.muted,
            weight: source.isLive ? .medium : .regular
        )
        subLabel.lineBreakMode = .byTruncatingTail
        subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [titleLabel, subLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(source.title) \(source.subtitle)")
        toolTip = "\(source.title)\n\(source.subtitle)"
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onSelect?(source.id)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if isSelected {
            WorkspaceTheme.selected.setFill()
            path.fill()
            WorkspaceTheme.accent.withAlphaComponent(0.35).setStroke()
            path.stroke()
        } else if hovered {
            WorkspaceTheme.selected.withAlphaComponent(0.45).setFill()
            path.fill()
        }
    }
}
