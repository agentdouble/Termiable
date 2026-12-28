import AppUI
import RemoteSSH
import AppKit

public final class ExplorerNode: NSObject {
    public let entry: ExplorerEntry
    public var children: [ExplorerNode]?
    public var loading = false
    public init(_ entry: ExplorerEntry) { self.entry = entry }
}

/// One lazy explorer and its editor buffers per session; switching tabs keeps them alive.
public final class FileExplorerView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSplitViewDelegate {
    public let outline = ExplorerOutlineView()
    public let editor = FileExplorerEditor()
    public let secondary = FileExplorerEditor()
    public let columns = NSSplitView()
    public let editors = NSSplitView()
    public let sidebar = NSView()
    public let editorArea = NSView()
    public let tabsScroll = NSScrollView()
    public let tabs = NSStackView()
    public let message = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    public let filesystem: FileExplorerFileSystem
    public let recovery: ExplorerRecovery
    public let queue = DispatchQueue(label: "Mimpli.FileExplorer", qos: .userInitiated)
    public var roots: [ExplorerNode] = []
    public var documents: [ExplorerDocument] = []
    public var selected: ExplorerDocument?
    public var sideDocument: ExplorerDocument?
    public var request = UUID()
    public var rootRequest = false
    public var draftWork: [UUID: DispatchWorkItem] = [:]
    public var saving: Set<UUID> = []
    public var timer: Timer?
    public let visibilityObserver = WindowVisibilityObserver()
    private var isAttachingWindow = false
    public var isPollingTimerActive: Bool { timer != nil }
    public var pollingInterval: TimeInterval { filesystem.connection == nil ? 2 : 5 }
    public var initialLayout = true
    public var restored = false
    public var expandedPaths: Set<String>
    public var state: FileExplorerState
    public var directories: (() -> [String])?
    public var remotePaneIDs: (() -> [UUID])?
    public var onState: ((FileExplorerState) -> Void)?

    public init(state: FileExplorerState, session: UUID, connection: SSHConnection?, recoveryRoot: URL? = nil) {
        self.state = state; filesystem = FileExplorerFileSystem(connection: connection)
        recovery = ExplorerRecovery(session: session, root: recoveryRoot)
        expandedPaths = Set(state.expandedPaths)
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
        clipsToBounds = true
        sidebar.frame = NSRect(x: 0, y: 0, width: 250, height: 560)
        editorArea.frame = NSRect(x: 251, y: 0, width: 649, height: 560)
        WorkspaceTheme.fill(sidebar, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.fill(editorArea, color: WorkspaceTheme.canvas)
        columns.isVertical = true; columns.dividerStyle = .thin; columns.delegate = self
        columns.addArrangedSubview(sidebar); columns.addArrangedSubview(editorArea)
        columns.frame = bounds; columns.autoresizingMask = [.width, .height]; addSubview(columns)
        buildSidebar(); buildEditors()
        outline.onOpen = { [weak self] pinned in self?.openSelection(pinned: pinned) }
        outline.onRename = { [weak self] in self?.renameItem(nil) }
        outline.onTrash = { [weak self] in self?.trashItem(nil) }
        outline.makeMenu = { [weak self] in self?.contextMenu() ?? NSMenu() }
        for view in [editor, secondary] {
            view.onEdit = { [weak self, weak view] document in
                guard let self else { return }
                (view === editor ? secondary : editor).synchronize(document)
                scheduleDraft(document); updateEditedTab(document); publishState()
            }
            view.onSave = { [weak self, weak view] in
                guard let self else { return }
                save(view === secondary ? sideDocument : selected)
            }
            view.onClose = { [weak self, weak view] in
                guard let self else { return }
                if view === secondary { closeSide() } else if let selected { close(selected) }
            }
            view.onSplit = { [weak self] in self?.splitEditor() }
        }
        editor.show(nil)
        visibilityObserver.onVisibilityChanged = { [weak self] isVisible in
            guard let self else { return }
            if isVisible {
                startPollingTimer()
                if !isAttachingWindow, !isHiddenOrHasHiddenAncestor {
                    refreshRoots()
                    refreshLoadedDirectories()
                }
            } else {
                stopPollingTimer()
            }
        }
    }

    public required init?(coder: NSCoder) { nil }
    deinit {
        stopPollingTimer()
        visibilityObserver.detach()
    }

    private func startPollingTimer() {
        guard window != nil, visibilityObserver.isVisible else {
            stopPollingTimer()
            return
        }
        if let timer, timer.isValid { return }
        stopPollingTimer()
        timer = Timer.scheduledTimer(withTimeInterval: pollingInterval, repeats: true) { [weak self] _ in
            guard let self, !isHiddenOrHasHiddenAncestor else { return }
            refreshRoots(); refreshLoadedDirectories()
        }
    }

    private func stopPollingTimer() {
        timer?.invalidate()
        timer = nil
    }
    public override func layout() {
        super.layout()
        if initialLayout, bounds.width > 0 {
            initialLayout = false; columns.adjustSubviews()
            columns.setPosition(min(250, bounds.width * 0.36), ofDividerAt: 0)
        }
        // NSOutlineView starts with a 100-point document width. Match the actual
        // sidebar, otherwise its cells truncate even though the pane has space.
        let width = max(100, sidebar.bounds.width)
        outline.setFrameSize(NSSize(width: width, height: outline.frame.height))
        outline.tableColumns.first?.width = width
    }
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopPollingTimer()
        guard let window else {
            visibilityObserver.detach()
            return
        }
        let restorePaths = state.paths
        let selectedPath = state.selectedPath.flatMap { restorePaths.contains($0) ? $0 : nil } ?? restorePaths.first
        isAttachingWindow = true
        visibilityObserver.attach(to: window)
        isAttachingWindow = false
        refreshRoots()
        if visibilityObserver.isVisible {
            startPollingTimer()
        }
        if !restored {
            restored = true
            for path in restorePaths { open(path, pinned: true, activate: path == selectedPath) }
        }
    }

    public func buildSidebar() {
        let title = WorkspaceTheme.label("Explorateur", size: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let newFile = button("doc.badge.plus", "Nouveau fichier", #selector(createFile))
        let newFolder = button("folder.badge.plus", "Nouveau dossier", #selector(createFolder))
        let refresh = button("arrow.clockwise", "Actualiser l’explorateur", #selector(refreshAll))
        let collapse = button("rectangle.compress.vertical", "Replier les dossiers", #selector(collapseAll))
        let header = NSStackView(views: [title, newFile, newFolder, refresh, collapse])
        header.spacing = 2; header.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 5)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("files"))
        column.resizingMask = []
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.autoresizesOutlineColumn = false
        outline.addTableColumn(column); outline.outlineTableColumn = column
        outline.headerView = nil; outline.rowHeight = 26; outline.indentationPerLevel = 15
        outline.backgroundColor = WorkspaceTheme.sidebar
        outline.style = .plain; outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.dataSource = self; outline.delegate = self
        outline.target = self; outline.action = #selector(clicked); outline.doubleAction = #selector(doubleClicked)
        outline.setAccessibilityLabel("Explorateur de fichiers")
        outline.registerForDraggedTypes([Self.dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        let scroll = NSScrollView(); scroll.documentView = outline
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.drawsBackground = false
        message.lineBreakMode = .byTruncatingMiddle
        message.setAccessibilityLabel("État de l’explorateur")
        for view in [header, scroll, message] { view.translatesAutoresizingMaskIntoConstraints = false; sidebar.addSubview(view) }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor), header.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            header.topAnchor.constraint(equalTo: sidebar.topAnchor), header.heightAnchor.constraint(equalToConstant: 34),
            scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor), scroll.bottomAnchor.constraint(equalTo: message.topAnchor, constant: -3),
            message.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8), message.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
            message.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -5), message.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    public func buildEditors() {
        tabs.orientation = .horizontal; tabs.spacing = 0
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabsScroll.documentView = tabs; tabsScroll.drawsBackground = false
        tabsScroll.hasHorizontalScroller = true; tabsScroll.autohidesScrollers = true
        tabsScroll.scrollerStyle = .overlay
        editors.isVertical = true; editors.dividerStyle = .thin
        editors.addArrangedSubview(editor)
        for view in [tabsScroll, editors] { view.translatesAutoresizingMaskIntoConstraints = false; editorArea.addSubview(view) }
        NSLayoutConstraint.activate([
            tabsScroll.leadingAnchor.constraint(equalTo: editorArea.leadingAnchor), tabsScroll.trailingAnchor.constraint(equalTo: editorArea.trailingAnchor),
            tabsScroll.topAnchor.constraint(equalTo: editorArea.topAnchor), tabsScroll.heightAnchor.constraint(equalToConstant: 36),
            tabs.leadingAnchor.constraint(equalTo: tabsScroll.contentView.leadingAnchor), tabs.topAnchor.constraint(equalTo: tabsScroll.contentView.topAnchor),
            tabs.heightAnchor.constraint(equalTo: tabsScroll.contentView.heightAnchor),
            editors.leadingAnchor.constraint(equalTo: editorArea.leadingAnchor), editors.trailingAnchor.constraint(equalTo: editorArea.trailingAnchor),
            editors.topAnchor.constraint(equalTo: tabsScroll.bottomAnchor), editors.bottomAnchor.constraint(equalTo: editorArea.bottomAnchor),
        ])
    }
    public func button(_ symbol: String, _ help: String, _ action: Selector) -> NSButton {
        let button = WorkspaceButton(symbol: symbol, help: help, symbolSize: 12)
        button.target = self; button.action = action
        return button
    }
    public func focus() { window?.makeFirstResponder(outline) }
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor,
              let responder = window?.firstResponder as? NSView,
              responder.isDescendant(of: self) else {
            return super.performKeyEquivalent(with: event)
        }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            let side = responder.isDescendant(of: secondary)
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "s": save(side ? sideDocument : selected); return true
            case "w":
                if side { closeSide(); return true }
                if let selected { close(selected); return true }
                return super.performKeyEquivalent(with: event)
            case "f":
                let active = side ? secondary : editor
                active.focus(); return active.textView.performKeyEquivalent(with: event)
            case "\\": splitEditor(); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { 150 }
    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { max(150, splitView.bounds.width - 180) }
    public func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        let available = max(0, splitView.bounds.width - splitView.dividerThickness)
        let preferred = min(max(150, sidebar.frame.width), max(150, available - 180))
        let width = min(preferred, available)
        sidebar.frame = NSRect(x: 0, y: 0, width: width, height: splitView.bounds.height)
        editorArea.frame = NSRect(x: width + splitView.dividerThickness, y: 0,
                                  width: max(0, available - width), height: splitView.bounds.height)
    }

}

extension FileExplorerView: DockFocusablePane {}
