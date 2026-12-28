import AppKit

struct DockDrag: Codable {
    static let type = NSPasteboard.PasteboardType("com.agentdouble.mimpli.session-tab")
    let session: UUID
    let tab: UUID
}

/// Native split groups reuse the existing content views and their running processes.
final class SessionDockView: NSView {
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onCloseOthers: ((UUID, [UUID]) -> Void)?
    var onCloseToRight: ((UUID, [UUID]) -> Void)?
    var canCloseBatch: (([UUID], UUID) -> Bool)?
    var onOpenInFinder: ((UUID) -> Void)?
    var onNewTerminal: ((UUID) -> Void)?
    var onNewChatable: ((UUID) -> Void)?
    var onNewCTO: ((UUID) -> Void)?
    var onNewChrome: ((UUID) -> Void)?
    var onFileExplorer: ((UUID) -> Void)?
    var onGitDiff: ((UUID) -> Void)?
    var onDrop: ((UUID, UUID, DockEdge, Int?) -> Void)?
    var onResize: ((UUID, Double) -> Void)?
    private var sessionID: UUID?
    private var model: SessionDockLayout?
    private var groups: [UUID: DockGroupView] = [:]
    private var rootView: NSView?
    private var structure = ""
    private var mouseMonitor: Any?
    private let preview = DockPreview()
    private var destination: (UUID, DockEdge, Int?)?
    private var topLeftHeaderInset: CGFloat = 0
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([DockDrag.type])
        preview.isHidden = true
        addSubview(preview)
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window, event.window === window,
                  !isHiddenOrHasHiddenAncestor, let model else { return event }
            let point = convert(event.locationInWindow, from: nil)
            if bounds.contains(point), let group = group(at: point), group.id != model.activeGroup {
                // Let clicks on the inactive group's tab bar handle tab selection/closing directly
                // without rebuilding the tab bar mid-click or launching a closing dormant pane.
                if let pane = groups[group.id] {
                    let barRect = pane.bar.convert(pane.bar.bounds, to: self)
                    if barRect.contains(point) { return event }
                }
                onSelect?(group.selected)
            }
            return event
        }
    }
    required init?(coder: NSCoder) { nil }
    deinit { if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) } }

    var tabBars: [SessionTabBar] {
        guard let model else { return [] }
        return model.root.groups.compactMap { groups[$0.id]?.bar }
    }

    func update(session: UUID, layout: SessionDockLayout, items: [SessionTabBar.Item], browserAvailable: Bool,
                content: (UUID) -> NSView?) {
        let rebuild = sessionID != session || structure != layout.root.structure
        sessionID = session
        model = layout
        let valid = Set(layout.root.groups.map(\.id))
        for id in Array(groups.keys) where !valid.contains(id) { groups.removeValue(forKey: id)?.removeFromSuperview() }
        let topLeftID = topLeftGroupID(in: layout.root)
        for group in layout.root.groups {
            let pane = groups[group.id] ?? DockGroupView()
            groups[group.id] = pane
            pane.bar.setLeadingInset(group.id == topLeftID ? topLeftHeaderInset : 0)
            pane.bar.dragSessionID = session
            pane.bar.allowsSingleTabClose = true
            pane.bar.browserAvailable = browserAvailable
            pane.bar.onSelect = { [weak self] in self?.onSelect?($0) }
            pane.bar.onClose = { [weak self] in self?.onClose?($0) }
            pane.bar.onCloseOthers = { [weak self] anchor, candidates in self?.onCloseOthers?(anchor, candidates) }
            pane.bar.onCloseToRight = { [weak self] anchor, candidates in self?.onCloseToRight?(anchor, candidates) }
            pane.bar.canCloseBatch = { [weak self] candidates, anchor in
                self?.canCloseBatch?(candidates, anchor) ?? !candidates.isEmpty
            }
            pane.bar.onOpenInFinder = { [weak self] in self?.onOpenInFinder?($0) }
            pane.bar.onNewTerminal = { [weak self] in self?.onNewTerminal?(group.id) }
            pane.bar.onNewChatable = { [weak self] in self?.onNewChatable?(group.id) }
            pane.bar.onNewCTO = { [weak self] in self?.onNewCTO?(group.id) }
            pane.bar.onNewChrome = { [weak self] in self?.onNewChrome?(group.id) }
            pane.bar.onFileExplorer = { [weak self] in self?.onFileExplorer?(group.id) }
            pane.bar.onGitDiff = { [weak self] in self?.onGitDiff?(group.id) }
            pane.bar.update(group.tabs.compactMap { id in items.first { $0.id == id } }, selectedID: group.selected)
            pane.highlight(layout.root.groups.count > 1 && group.id == layout.activeGroup)
            pane.show(content(group.selected))
        }
        if rebuild {
            rootView?.removeFromSuperview()
            // Empty each old split before attaching the reused group views.
            for group in groups.values { group.removeFromSuperview() }
            let root = build(layout.root)
            root.frame = bounds
            root.autoresizingMask = [.width, .height]
            addSubview(root, positioned: .below, relativeTo: preview)
            rootView = root
            structure = layout.root.structure
        }
        needsLayout = true
    }

    func setTopLeftHeaderInset(_ inset: CGFloat) {
        topLeftHeaderInset = max(0, inset.rounded())
        guard let root = model?.root else { return }
        let topLeftID = topLeftGroupID(in: root)
        for (id, pane) in groups {
            pane.bar.setLeadingInset(id == topLeftID ? topLeftHeaderInset : 0)
        }
    }

    private func topLeftGroupID(in node: DockNode) -> UUID {
        switch node {
        case .group(let group): return group.id
        case .split(_, _, _, let first, _): return topLeftGroupID(in: first)
        }
    }

    func updateTitle(_ title: String, for tab: UUID) {
        for group in groups.values { group.bar.updateTitle(title, for: tab) }
    }

    override func layout() {
        super.layout()
        rootView?.frame = bounds
    }

    private func build(_ node: DockNode) -> NSView {
        switch node {
        case .group(let group): return groups[group.id]!
        case .split(let id, let direction, let fraction, let first, let second):
            let split = DockSplitView(direction: direction, fraction: fraction)
            split.addArrangedSubview(build(first))
            split.addArrangedSubview(build(second))
            split.onResize = { [weak self] value in self?.onResize?(id, value) }
            return split
        }
    }

    private func group(at point: NSPoint) -> DockGroup? {
        model?.root.groups.first { group in
            guard let view = groups[group.id] else { return false }
            return view.convert(view.bounds, to: self).contains(point)
        }
    }

    private func drag(_ info: NSDraggingInfo) -> DockDrag? {
        guard info.draggingSource is DraggableTabButton,
              let data = info.draggingPasteboard.data(forType: DockDrag.type),
              let value = try? JSONDecoder().decode(DockDrag.self, from: data), value.session == sessionID,
              model?.root.groups.contains(where: { $0.tabs.contains(value.tab) }) == true else { return nil }
        return value
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        clearPreview()
        guard let drag = drag(sender), let model else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        guard let group = group(at: point), let pane = groups[group.id] else { return [] }
        let local = pane.convert(point, from: self)
        let header = local.y < 36
        let edge = header ? DockEdge.center : Self.edge(at: local, in: pane.bounds)
        guard model.canMove(drag.tab, to: group.id, edge: edge) else { return [] }
        let index = header ? pane.bar.insertionIndex(at: sender.draggingLocation) : nil
        destination = (group.id, edge, index)
        var rect = pane.convert(pane.bounds, to: self)
        switch edge {
        case .left: rect.size.width /= 2
        case .right: rect.origin.x += rect.width / 2; rect.size.width /= 2
        case .top: rect.size.height /= 2
        case .bottom: rect.origin.y += rect.height / 2; rect.size.height /= 2
        case .center:
            if header { rect.size.height = 36 }
        }
        preview.frame = rect.insetBy(dx: 3, dy: 3)
        preview.isHidden = false
        return .move
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { clearPreview() }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { clearPreview() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { destination != nil && drag(sender) != nil }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let value = drag(sender), let (group, edge, index) = destination else { clearPreview(); return false }
        clearPreview()
        onDrop?(value.tab, group, edge, index)
        return true
    }
    private func clearPreview() { destination = nil; preview.isHidden = true }

    static func edge(at point: NSPoint, in bounds: NSRect) -> DockEdge {
        let x = (point.x - bounds.minX) / max(1, bounds.width)
        let y = (point.y - bounds.minY) / max(1, bounds.height)
        let candidates: [(DockEdge, CGFloat)] = [(.left, x), (.right, 1 - x), (.top, y), (.bottom, 1 - y)]
        let nearest = candidates.min { $0.1 < $1.1 }!
        return nearest.1 < 0.25 ? nearest.0 : .center
    }
}

private final class DockPreview: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.spark.withAlphaComponent(0.2))
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.spark)
        layer?.borderWidth = 2
        layer?.cornerRadius = 6
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class DockGroupView: NSView {
    let bar = SessionTabBar()
    private var content: NSView?
    private var contentConstraints: [NSLayoutConstraint] = []
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame.isEmpty ? NSRect(x: 0, y: 0, width: 320, height: 200) : frame)
        wantsLayer = true
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.spark)
        bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 36)
        addSubview(bar)
    }
    required init?(coder: NSCoder) { nil }
    func highlight(_ active: Bool) { layer?.borderWidth = active ? 1 : 0 }
    func show(_ view: NSView?) {
        if content === view, view?.superview === self {
            (view as? TerminalSplitView)?.mountTerminals()
            return
        }
        NSLayoutConstraint.deactivate(contentConstraints)
        contentConstraints = []
        // Another group may already have adopted this view.
        if content?.superview === self { content?.removeFromSuperview() }
        content = view
        if let view {
            if view.superview != nil, view.superview !== self { view.removeFromSuperview() }
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view, positioned: .below, relativeTo: bar)
            let top = view.topAnchor.constraint(equalTo: topAnchor, constant: 36)
            top.priority = NSLayoutConstraint.Priority(999)
            let bottom = view.bottomAnchor.constraint(equalTo: bottomAnchor)
            bottom.priority = NSLayoutConstraint.Priority(999)
            contentConstraints = [
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                top,
                bottom,
            ]
            NSLayoutConstraint.activate(contentConstraints)
            (view as? TerminalSplitView)?.mountTerminals()
        }
        needsLayout = true
    }
    override func layout() {
        super.layout()
        bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: min(36, bounds.height))
    }
}

private final class DockSplitView: NSSplitView, NSSplitViewDelegate {
    var onResize: ((Double) -> Void)?
    private var fraction: Double
    private var applying = false
    override var isFlipped: Bool { true }
    override var dividerThickness: CGFloat { 5 }
    override var dividerColor: NSColor { WorkspaceTheme.border }
    init(direction: TerminalSplitDirection, fraction: Double) {
        self.fraction = fraction.isFinite ? max(0.05, min(0.95, fraction)) : 0.5
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        isVertical = direction == .right
        dividerStyle = .thin
        delegate = self
    }
    required init?(coder: NSCoder) { nil }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard arrangedSubviews.count == 2 else { return }
        applying = true
        super.resizeSubviews(withOldSize: oldSize)
        setPosition(max(0, extent - dividerThickness) * fraction, ofDividerAt: 0)
        applying = false
    }
    private var extent: CGFloat { isVertical ? bounds.width : bounds.height }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !applying, arrangedSubviews.count == 2, extent > dividerThickness else { return }
        let first = arrangedSubviews[0].frame
        fraction = (isVertical ? first.width : first.height) / (extent - dividerThickness)
        onResize?(fraction)
    }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate value: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        value + min(isVertical ? 160 : 90, max(0, extent - dividerThickness) / 4)
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate value: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        value - min(isVertical ? 160 : 90, max(0, extent - dividerThickness) / 4)
    }
}
