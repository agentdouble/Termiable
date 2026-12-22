import AppUI
import RemoteSSH
import AppKit

public final class GitDiffTableView: NSTableView {
    public var makeMenu: (() -> NSMenu?)?

    public override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return makeMenu?()
    }
}

/// Live, real-time Git Diff panel per session; stays synchronized via FSEvents locally and polling over SSH.
public final class GitDiffView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSplitViewDelegate, NSTextFieldDelegate {
    private enum Selection: Equatable {
        case allFiles
        case file(String)
    }

    private static let localWatchedPollingInterval: TimeInterval = 20.0
    private static let localFallbackPollingInterval: TimeInterval = 2.0
    private static let remotePollingInterval: TimeInterval = 3.5

    public let service: GitDiffService
    public let queue = DispatchQueue(label: "Mimpli.GitDiff", qos: .userInitiated)
    private let watcher = GitDiffWatcher()
    private let visibilityObserver = WindowVisibilityObserver()
    private var timer: Timer?
    private var activePollingInterval: TimeInterval?
    private var isAttachingWindow = false

    public var isPollingTimerActive: Bool {
        timer != nil
    }

    public var pollingInterval: TimeInterval {
        if service.connection != nil {
            return Self.remotePollingInterval
        }
        return watcher.isWatching ? Self.localWatchedPollingInterval : Self.localFallbackPollingInterval
    }

    public var state: GitDiffState
    public var directories: (() -> [String])?
    public var remotePaneIDs: (() -> [UUID])?
    public var onState: ((GitDiffState) -> Void)?
    public var onOpenFile: ((String) -> Void)?

    public private(set) var snapshot: GitDiffSnapshot?
    private var filteredFiles: [GitDiffFile] = []
    private var selection: Selection = .allFiles
    private var scope: GitDiffScope
    private var viewMode: GitDiffViewMode
    private var preferredRepoRoot: String?

    private var isRefreshing = false
    private var needsAnotherRefresh = false
    private var pendingForceRender = false
    private var pendingMutationError: String?
    private var refreshToken = UUID()
    private var initialLayout = true
    private var ignoringSelectionChange = false

    // Top bar
    private let topBar = NSView()
    private let liveDot = NSView()
    private let branchIcon = NSImageView()
    private let branchLabel = WorkspaceTheme.label("Git Diff", size: 12.5, weight: .semibold)
    private let syncLabel = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let repoPopup: NSPopUpButton = WorkspacePopUpButton()
    private var scopeButtons: [GitDiffScope: WorkspaceButton] = [:]
    private let totalAdditionsLabel = WorkspaceTheme.label("", size: 11.5, color: GitDiffColors.additionText, weight: .medium)
    private let totalDeletionsLabel = WorkspaceTheme.label("", size: 11.5, color: GitDiffColors.deletionText, weight: .medium)
    private var modeButtons: [GitDiffViewMode: WorkspaceButton] = [:]
    private let refreshButton = WorkspaceButton(symbol: "arrow.clockwise", help: "Actualiser Git Diff (⌘R)", symbolSize: 12)

    // Split body
    public let columns = NSSplitView()
    public let sidebar = NSView()
    public let diffArea = NSView()

    // Sidebar
    public let filterField = NSTextField()
    public let fileTable = GitDiffTableView()
    private let sidebarStatus = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)

    // Diff header + code view
    private let diffHeader = NSView()
    private let fileStatusBadge = WorkspaceTheme.label("", size: 11, weight: .bold)
    private let filePathLabel = WorkspaceTheme.label("", size: 12, weight: .medium)
    private let fileStatsLabel = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted)
    private let prevHunkButton = WorkspaceButton(symbol: "chevron.up", help: "Bloc précédent (⌥↑)", symbolSize: 11)
    private let nextHunkButton = WorkspaceButton(symbol: "chevron.down", help: "Bloc suivant (⌥↓)", symbolSize: 11)
    private let stageToggleButton = WorkspaceButton("Indexer")
    private let openFileButton = WorkspaceButton(symbol: "doc.text", help: "Ouvrir dans l’explorateur", symbolSize: 12)
    private let copyDiffButton = WorkspaceButton(symbol: "doc.on.doc", help: "Copier le diff", symbolSize: 12)
    public let codeView = GitDiffCodeView()

    public init(state: GitDiffState, connection: SSHConnection?) {
        self.state = state
        self.service = GitDiffService(connection: connection)
        self.scope = state.scope ?? .all
        self.viewMode = state.viewMode ?? .unified
        self.preferredRepoRoot = state.repositoryRoot
        if let selectedPath = state.selectedPath, !selectedPath.isEmpty {
            self.selection = .file(selectedPath)
        } else {
            self.selection = .allFiles
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
        clipsToBounds = true
        sidebar.frame = NSRect(x: 0, y: 0, width: 250, height: 520)
        diffArea.frame = NSRect(x: 251, y: 0, width: 649, height: 520)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        buildTopBar()
        buildColumns()
        buildSidebar()
        buildDiffArea()
        updateScopeButtons()
        updateModeButtons()

        watcher.onChange = { [weak self] in
            guard let self, !isHiddenOrHasHiddenAncestor else { return }
            refreshNow()
        }

        visibilityObserver.onVisibilityChanged = { [weak self] isVisible in
            guard let self else { return }
            if isVisible {
                updatePollingTimer()
                if !isAttachingWindow, !isHiddenOrHasHiddenAncestor {
                    refreshNow()
                }
            } else {
                stopPollingTimer()
            }
        }
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        stopMonitoring()
    }

    public func stopMonitoring() {
        watcher.stop()
        stopPollingTimer()
        visibilityObserver.detach()
    }

    private func updatePollingTimer() {
        guard window != nil, visibilityObserver.isVisible else {
            stopPollingTimer()
            return
        }
        let targetInterval = pollingInterval
        if let timer, timer.isValid, activePollingInterval == targetInterval {
            return
        }
        stopPollingTimer()
        activePollingInterval = targetInterval
        timer = Timer.scheduledTimer(withTimeInterval: targetInterval, repeats: true) { [weak self] _ in
            guard let self, !isHiddenOrHasHiddenAncestor else { return }
            refreshNow()
        }
    }

    private func stopPollingTimer() {
        timer?.invalidate()
        timer = nil
        activePollingInterval = nil
    }

    public func focus() {
        window?.makeFirstResponder(fileTable)
    }

    public override func layout() {
        super.layout()
        if initialLayout, bounds.width > 0 {
            initialLayout = false
            columns.adjustSubviews()
            columns.setPosition(min(250, max(150, bounds.width * 0.30)), ofDividerAt: 0)
        }
        let compactTopBar = bounds.width > 0 && bounds.width < 520
        let adds = snapshot?.totalAdditions ?? 0
        let dels = snapshot?.totalDeletions ?? 0
        let isRepo = snapshot?.isRepository == true
        totalAdditionsLabel.isHidden = compactTopBar || !isRepo || adds == 0
        totalDeletionsLabel.isHidden = compactTopBar || !isRepo || dels == 0
        let width = max(120, sidebar.bounds.width)
        fileTable.tableColumns.first?.width = width
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopMonitoring()
        guard let window else { return }
        isAttachingWindow = true
        visibilityObserver.attach(to: window)
        isAttachingWindow = false
        refreshNow()
        updatePollingTimer()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        branchIcon.image = WorkspaceTheme.symbol("arrow.triangle.branch", size: 12, weight: .semibold, color: WorkspaceTheme.muted)
        fileTable.backgroundColor = WorkspaceTheme.sidebar
        let selectedRow = fileTable.selectedRow
        ignoringSelectionChange = true
        fileTable.reloadData()
        if selectedRow >= 0 && selectedRow < fileTable.numberOfRows {
            fileTable.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false)
        }
        ignoringSelectionChange = false
        if let snapshot {
            updateTopBar(snapshot: snapshot)
            updateLiveIndicator(snapshot: snapshot, error: nil)
            renderSelectedDiff(preserveScroll: true)
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor,
              let responder = window?.firstResponder as? NSView,
              responder.isDescendant(of: self) else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r":
                refreshNow(forceRender: true)
                return true
            case "f":
                codeView.focusFindBar()
                return true
            default: break
            }
        }
        if flags == .option {
            if event.keyCode == 126 { codeView.jumpToHunk(delta: -1); return true }
            if event.keyCode == 125 { codeView.jumpToHunk(delta: 1); return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - UI Construction

    private func buildTopBar() {
        WorkspaceTheme.fill(topBar, color: WorkspaceTheme.sidebar)
        let topBorder = NSView()
        WorkspaceTheme.fill(topBorder, color: WorkspaceTheme.border)

        liveDot.wantsLayer = true
        liveDot.layer?.cornerRadius = 3.5
        WorkspaceTheme.fill(liveDot, color: WorkspaceTheme.muted)
        liveDot.toolTip = "Suivi de Git en temps réel"

        branchIcon.image = WorkspaceTheme.symbol("arrow.triangle.branch", size: 12, weight: .semibold, color: WorkspaceTheme.muted)
        branchLabel.font = WorkspaceTheme.mono(12, weight: .semibold)
        branchLabel.lineBreakMode = .byTruncatingTail
        branchLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        syncLabel.font = WorkspaceTheme.mono(11, weight: .regular)
        syncLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        syncLabel.isHidden = true

        repoPopup.controlSize = .small
        repoPopup.font = WorkspaceTheme.ui(11.5)
        repoPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        repoPopup.target = self
        repoPopup.action = #selector(repoChanged)
        repoPopup.isHidden = true
        repoPopup.setAccessibilityLabel("Dépôt Git")

        let scopePill = makePill()
        let scopeStack = NSStackView()
        scopeStack.spacing = 2
        scopeStack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        for item in GitDiffScope.allCases {
            let button = WorkspaceButton(item.title)
            button.outlined = false
            button.font = WorkspaceTheme.ui(11.5, weight: .medium)
            button.target = self
            button.action = #selector(selectScope(_:))
            button.tag = GitDiffScope.allCases.firstIndex(of: item) ?? 0
            scopeButtons[item] = button
            scopeStack.addArrangedSubview(button)
        }
        embed(scopeStack, in: scopePill)

        totalAdditionsLabel.font = WorkspaceTheme.mono(11.5, weight: .semibold)
        totalDeletionsLabel.font = WorkspaceTheme.mono(11.5, weight: .semibold)

        let modePill = makePill()
        let modeStack = NSStackView()
        modeStack.spacing = 2
        modeStack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        for mode in GitDiffViewMode.allCases {
            let symbol = mode == .unified ? "list.bullet.rectangle" : "rectangle.split.2x1"
            let button = WorkspaceButton(symbol: symbol, help: "\(mode.title) diff", symbolSize: 12)
            button.outlined = false
            button.target = self
            button.action = #selector(selectViewMode(_:))
            button.tag = GitDiffViewMode.allCases.firstIndex(of: mode) ?? 0
            modeButtons[mode] = button
            modeStack.addArrangedSubview(button)
        }
        embed(modeStack, in: modePill)

        refreshButton.target = self
        refreshButton.action = #selector(manualRefresh)

        let leftStack = NSStackView(views: [liveDot, branchIcon, branchLabel, syncLabel, repoPopup])
        leftStack.spacing = 6
        leftStack.alignment = .centerY

        let rightStack = NSStackView(views: [scopePill, totalAdditionsLabel, totalDeletionsLabel, modePill, refreshButton])
        rightStack.spacing = 8
        rightStack.alignment = .centerY
        rightStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        for view in [topBar, topBorder] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [leftStack, rightStack] {
            view.translatesAutoresizingMaskIntoConstraints = false
            topBar.addSubview(view)
        }

        let leftTrailing = leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -10)
        leftTrailing.priority = NSLayoutConstraint.Priority(450)
        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 38),

            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorder.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 1),

            liveDot.widthAnchor.constraint(equalToConstant: 7),
            liveDot.heightAnchor.constraint(equalToConstant: 7),
            branchIcon.widthAnchor.constraint(equalToConstant: 14),
            branchIcon.heightAnchor.constraint(equalToConstant: 14),

            leftStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 12),
            leftStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            leftTrailing,

            rightStack.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -8),
            rightStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
        ])
    }

    private func buildColumns() {
        WorkspaceTheme.fill(sidebar, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.fill(diffArea, color: WorkspaceTheme.canvas)
        columns.isVertical = true
        columns.dividerStyle = .thin
        columns.delegate = self
        columns.addArrangedSubview(sidebar)
        columns.addArrangedSubview(diffArea)
        columns.translatesAutoresizingMaskIntoConstraints = false
        addSubview(columns)
        NSLayoutConstraint.activate([
            columns.leadingAnchor.constraint(equalTo: leadingAnchor),
            columns.trailingAnchor.constraint(equalTo: trailingAnchor),
            columns.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 1),
            columns.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func buildSidebar() {
        let filterFrame = NSView()
        WorkspaceTheme.fill(filterFrame, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(filterFrame, color: WorkspaceTheme.border)
        filterFrame.layer?.borderWidth = 1
        filterFrame.layer?.cornerRadius = 6

        let filterIcon = NSImageView()
        filterIcon.image = WorkspaceTheme.symbol("line.3.horizontal.decrease.circle", size: 12, color: WorkspaceTheme.muted)
        filterField.font = WorkspaceTheme.ui(12)
        filterField.textColor = WorkspaceTheme.text
        filterField.backgroundColor = .clear
        filterField.drawsBackground = false
        filterField.isBordered = false
        filterField.isBezeled = false
        filterField.focusRingType = .none
        filterField.placeholderAttributedString = NSAttributedString(
            string: "Filtrer les fichiers…",
            attributes: [.font: WorkspaceTheme.ui(12), .foregroundColor: WorkspaceTheme.muted]
        )
        filterField.delegate = self
        filterField.setAccessibilityLabel("Filtrer les fichiers modifiés")

        for view in [filterIcon, filterField] {
            view.translatesAutoresizingMaskIntoConstraints = false
            filterFrame.addSubview(view)
        }
        NSLayoutConstraint.activate([
            filterFrame.heightAnchor.constraint(equalToConstant: 28),
            filterIcon.leadingAnchor.constraint(equalTo: filterFrame.leadingAnchor, constant: 8),
            filterIcon.centerYAnchor.constraint(equalTo: filterFrame.centerYAnchor),
            filterIcon.widthAnchor.constraint(equalToConstant: 14),
            filterIcon.heightAnchor.constraint(equalToConstant: 14),
            filterField.leadingAnchor.constraint(equalTo: filterIcon.trailingAnchor, constant: 6),
            filterField.trailingAnchor.constraint(equalTo: filterFrame.trailingAnchor, constant: -8),
            filterField.centerYAnchor.constraint(equalTo: filterFrame.centerYAnchor),
        ])

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diff-file"))
        column.resizingMask = .autoresizingMask
        fileTable.addTableColumn(column)
        fileTable.headerView = nil
        fileTable.backgroundColor = WorkspaceTheme.sidebar
        fileTable.style = .plain
        fileTable.intercellSpacing = NSSize(width: 0, height: 1)
        fileTable.dataSource = self
        fileTable.delegate = self
        fileTable.setAccessibilityLabel("Fichiers modifiés")
        fileTable.makeMenu = { [weak self] in self?.contextMenu() }

        let scroll = NSScrollView()
        scroll.documentView = fileTable
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        sidebarStatus.lineBreakMode = .byTruncatingMiddle
        sidebarStatus.setAccessibilityLabel("État de Git Diff")

        for view in [filterFrame, scroll, sidebarStatus] {
            view.translatesAutoresizingMaskIntoConstraints = false
            sidebar.addSubview(view)
        }
        NSLayoutConstraint.activate([
            filterFrame.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            filterFrame.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
            filterFrame.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 8),

            scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: filterFrame.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: sidebarStatus.topAnchor, constant: -4),

            sidebarStatus.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            sidebarStatus.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
            sidebarStatus.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -5),
            sidebarStatus.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    private func buildDiffArea() {
        WorkspaceTheme.fill(diffHeader, color: WorkspaceTheme.canvas)
        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)

        fileStatusBadge.font = WorkspaceTheme.mono(11, weight: .bold)
        fileStatusBadge.alignment = .center
        filePathLabel.font = WorkspaceTheme.mono(12, weight: .medium)
        filePathLabel.lineBreakMode = .byTruncatingHead
        filePathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fileStatsLabel.font = WorkspaceTheme.mono(11.5, weight: .regular)
        fileStatsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        prevHunkButton.target = self
        prevHunkButton.action = #selector(previousHunk)
        nextHunkButton.target = self
        nextHunkButton.action = #selector(nextHunk)
        stageToggleButton.font = WorkspaceTheme.ui(11.5, weight: .medium)
        stageToggleButton.target = self
        stageToggleButton.action = #selector(toggleStageSelected)
        stageToggleButton.isHidden = true
        openFileButton.target = self
        openFileButton.action = #selector(openSelectedInExplorer)
        openFileButton.isHidden = true
        copyDiffButton.target = self
        copyDiffButton.action = #selector(copyCurrentDiff)

        let leftInfo = NSStackView(views: [fileStatusBadge, filePathLabel, fileStatsLabel])
        leftInfo.spacing = 8
        leftInfo.alignment = .centerY

        let actions = NSStackView(views: [prevHunkButton, nextHunkButton, stageToggleButton, openFileButton, copyDiffButton])
        actions.spacing = 4
        actions.alignment = .centerY
        actions.setContentCompressionResistancePriority(.required, for: .horizontal)

        for view in [leftInfo, actions] {
            view.translatesAutoresizingMaskIntoConstraints = false
            diffHeader.addSubview(view)
        }
        for view in [diffHeader, divider, codeView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            diffArea.addSubview(view)
        }

        let leftInfoTrailing = leftInfo.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -8)
        leftInfoTrailing.priority = NSLayoutConstraint.Priority(450)
        NSLayoutConstraint.activate([
            diffHeader.leadingAnchor.constraint(equalTo: diffArea.leadingAnchor),
            diffHeader.trailingAnchor.constraint(equalTo: diffArea.trailingAnchor),
            diffHeader.topAnchor.constraint(equalTo: diffArea.topAnchor),
            diffHeader.heightAnchor.constraint(equalToConstant: 34),

            leftInfo.leadingAnchor.constraint(equalTo: diffHeader.leadingAnchor, constant: 12),
            leftInfo.centerYAnchor.constraint(equalTo: diffHeader.centerYAnchor),
            leftInfoTrailing,

            actions.trailingAnchor.constraint(equalTo: diffHeader.trailingAnchor, constant: -8),
            actions.centerYAnchor.constraint(equalTo: diffHeader.centerYAnchor),

            divider.leadingAnchor.constraint(equalTo: diffArea.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: diffArea.trailingAnchor),
            divider.topAnchor.constraint(equalTo: diffHeader.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            codeView.leadingAnchor.constraint(equalTo: diffArea.leadingAnchor),
            codeView.trailingAnchor.constraint(equalTo: diffArea.trailingAnchor),
            codeView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            codeView.bottomAnchor.constraint(equalTo: diffArea.bottomAnchor),
        ])
    }

    private func makePill() -> NSView {
        let view = NSView()
        WorkspaceTheme.fill(view, color: WorkspaceTheme.canvas)
        WorkspaceTheme.setBorder(view, color: WorkspaceTheme.border)
        view.layer?.borderWidth = 1
        view.layer?.cornerRadius = 7
        return view
    }

    private func embed(_ child: NSView, in container: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    // MARK: - Refresh Pipeline

    public func refreshNow(forceRender: Bool = false, preservingError: String? = nil) {
        if let preservingError {
            pendingMutationError = preservingError
        }
        if isRefreshing {
            needsAnotherRefresh = true
            if forceRender { pendingForceRender = true }
            return
        }
        let dirs = directories?() ?? []
        let remotePanes = remotePaneIDs?() ?? []
        let requestedScope = scope
        let requestedRepo = preferredRepoRoot
        let token = UUID()
        refreshToken = token
        isRefreshing = true
        let errorToPreserve = pendingMutationError
        pendingMutationError = nil

        queue.async { [weak self, service] in
            let result = Result {
                try service.snapshot(directories: dirs, remotePanes: remotePanes, preferredRoot: requestedRepo, scope: requestedScope)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                isRefreshing = false
                if refreshToken == token {
                    switch result {
                    case .success(let newSnapshot):
                        applySnapshot(newSnapshot, forceRender: forceRender, preservingError: errorToPreserve)
                    case .failure(let error):
                        showStatusError(error.localizedDescription)
                    }
                }
                if needsAnotherRefresh {
                    let nextForce = pendingForceRender
                    needsAnotherRefresh = false
                    pendingForceRender = false
                    refreshNow(forceRender: nextForce)
                }
            }
        }
    }

    private func applySnapshot(_ newSnapshot: GitDiffSnapshot, forceRender: Bool, preservingError: String? = nil) {
        // Keep FSEvents attached to the active local repository root and gitDir (including worktrees).
        if service.connection == nil, window != nil {
            if let root = newSnapshot.repositoryRoot {
                let watchPaths = [root, newSnapshot.gitDir].compactMap { $0 }
                watcher.watch(paths: watchPaths)
            } else {
                watcher.stop()
            }
        }
        updatePollingTimer()

        let changed = forceRender || snapshot != newSnapshot
        snapshot = newSnapshot
        if let root = newSnapshot.repositoryRoot, preferredRepoRoot != root {
            preferredRepoRoot = root
            publishState()
        }

        guard changed else {
            updateLiveIndicator(snapshot: newSnapshot, error: preservingError)
            return
        }

        updateTopBar(snapshot: newSnapshot)
        rebuildFilteredFiles(preserveScroll: true)
        updateLiveIndicator(snapshot: newSnapshot, error: preservingError)
    }

    private func updateTopBar(snapshot: GitDiffSnapshot) {
        if snapshot.isRepository {
            branchLabel.stringValue = snapshot.branch
            branchLabel.toolTip = snapshot.repositoryRoot
            var syncParts: [String] = []
            if snapshot.ahead > 0 { syncParts.append("↑\(snapshot.ahead)") }
            if snapshot.behind > 0 { syncParts.append("↓\(snapshot.behind)") }
            syncLabel.stringValue = syncParts.joined(separator: " ")
            syncLabel.isHidden = syncParts.isEmpty

            if snapshot.repositories.count > 1 {
                repoPopup.removeAllItems()
                for repo in snapshot.repositories {
                    repoPopup.addItem(withTitle: repo.name)
                    repoPopup.lastItem?.representedObject = repo.root
                    repoPopup.lastItem?.toolTip = repo.root
                }
                if let idx = snapshot.repositories.firstIndex(where: { $0.root == snapshot.repositoryRoot }) {
                    repoPopup.selectItem(at: idx)
                }
                repoPopup.isHidden = false
            } else {
                repoPopup.isHidden = true
            }

            let compactTopBar = bounds.width > 0 && bounds.width < 520
            let adds = snapshot.totalAdditions
            let dels = snapshot.totalDeletions
            totalAdditionsLabel.stringValue = adds > 0 ? "+\(adds)" : ""
            totalDeletionsLabel.stringValue = dels > 0 ? "−\(dels)" : ""
            totalAdditionsLabel.isHidden = compactTopBar || adds == 0
            totalDeletionsLabel.isHidden = compactTopBar || dels == 0
        } else {
            branchLabel.stringValue = "Aucun dépôt"
            branchLabel.toolTip = snapshot.searchedDirectories.first
            syncLabel.isHidden = true
            repoPopup.isHidden = true
            totalAdditionsLabel.isHidden = true
            totalDeletionsLabel.isHidden = true
        }
        updateScopeButtons()
    }

    private func updateScopeButtons() {
        let counts = snapshot?.counts ?? .zero
        for item in GitDiffScope.allCases {
            guard let button = scopeButtons[item] else { continue }
            let count: Int
            switch item {
            case .all: count = counts.all
            case .unstaged: count = counts.unstaged
            case .staged: count = counts.staged
            }
            button.title = count > 0 ? "\(item.title) \(count)" : item.title
            button.emphasized = item == scope
        }
    }

    private func updateModeButtons() {
        for mode in GitDiffViewMode.allCases {
            modeButtons[mode]?.emphasized = mode == viewMode
        }
    }

    private func updateLiveIndicator(snapshot: GitDiffSnapshot, error: String?) {
        if let error {
            WorkspaceTheme.fill(liveDot, color: WorkspaceTheme.attention)
            sidebarStatus.stringValue = error
            sidebarStatus.toolTip = error
            return
        }
        if snapshot.isRepository {
            WorkspaceTheme.fill(liveDot, color: GitDiffColors.liveDot)
            if snapshot.truncated {
                sidebarStatus.stringValue = "En direct · Diff volumineux tronqué"
            } else if service.connection != nil {
                sidebarStatus.stringValue = "SSH en direct · \(snapshot.files.count) \(snapshot.files.count == 1 ? "fichier" : "fichiers")"
            } else {
                sidebarStatus.stringValue = "En direct · \(snapshot.files.count) \(snapshot.files.count == 1 ? "fichier" : "fichiers")"
            }
            sidebarStatus.toolTip = snapshot.repositoryRoot
        } else {
            WorkspaceTheme.fill(liveDot, color: WorkspaceTheme.muted)
            sidebarStatus.stringValue = snapshot.searchedDirectories.first ?? "Aucun dossier"
            sidebarStatus.toolTip = sidebarStatus.stringValue
        }
    }

    private func showStatusError(_ message: String) {
        WorkspaceTheme.fill(liveDot, color: WorkspaceTheme.attention)
        sidebarStatus.stringValue = message
        sidebarStatus.toolTip = message
    }

    // MARK: - File List & Selection

    private var showsAllChangesRow: Bool {
        let query = filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty && !filteredFiles.isEmpty
    }

    private func rebuildFilteredFiles(preserveScroll: Bool) {
        let files = snapshot?.files ?? []
        let query = filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty {
            filteredFiles = files
        } else {
            filteredFiles = files.filter {
                $0.path.lowercased().contains(query) || ($0.oldPath?.lowercased().contains(query) == true)
            }
        }

        // Preserve current selection if still valid; otherwise pick the best default.
        let previousSelection = selection
        switch selection {
        case .allFiles:
            if !showsAllChangesRow, let first = filteredFiles.first {
                selection = .file(first.path)
            }
        case .file(let path):
            if !filteredFiles.contains(where: { $0.path == path }) {
                if showsAllChangesRow { selection = .allFiles }
                else if let first = filteredFiles.first { selection = .file(first.path) }
                else { selection = .allFiles }
            }
        }

        ignoringSelectionChange = true
        fileTable.reloadData()
        if let row = rowIndex(for: selection) {
            fileTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            fileTable.deselectAll(nil)
        }
        ignoringSelectionChange = false

        renderSelectedDiff(preserveScroll: preserveScroll && previousSelection == selection)
    }

    private func rowIndex(for target: Selection) -> Int? {
        switch target {
        case .allFiles:
            return showsAllChangesRow ? 0 : nil
        case .file(let path):
            guard let idx = filteredFiles.firstIndex(where: { $0.path == path }) else { return nil }
            return showsAllChangesRow ? idx + 1 : idx
        }
    }

    private func selection(forRow row: Int) -> Selection? {
        guard row >= 0 else { return nil }
        if showsAllChangesRow {
            if row == 0 { return .allFiles }
            let idx = row - 1
            return filteredFiles.indices.contains(idx) ? .file(filteredFiles[idx].path) : nil
        }
        return filteredFiles.indices.contains(row) ? .file(filteredFiles[row].path) : nil
    }

    private var selectedFile: GitDiffFile? {
        guard case .file(let path) = selection else { return nil }
        return filteredFiles.first { $0.path == path }
    }

    private func renderSelectedDiff(preserveScroll: Bool) {
        guard let snapshot else {
            updateDiffHeader(files: [], single: nil)
            codeView.showEmpty(symbol: "arrow.triangle.branch", title: "Lecture de l’état Git…", subtitle: "")
            return
        }
        guard snapshot.isRepository else {
            updateDiffHeader(files: [], single: nil)
            let dir = snapshot.searchedDirectories.first ?? ""
            codeView.showEmpty(
                symbol: "arrow.triangle.branch",
                title: "Ce dossier n’est pas un dépôt Git",
                subtitle: dir.isEmpty ? "Ouvrez une session dans un dépôt Git pour suivre les modifications en temps réel." : dir
            )
            return
        }
        if snapshot.files.isEmpty {
            updateDiffHeader(files: [], single: nil)
            let subtitle: String
            switch scope {
            case .all: subtitle = "Les modifications faites dans le terminal ou l’éditeur apparaîtront ici automatiquement."
            case .unstaged: subtitle = "Aucune modification non indexée ni fichier non suivi dans \(snapshot.branch)."
            case .staged: subtitle = "Aucune modification n’est prête pour un commit."
            }
            codeView.showEmpty(symbol: "checkmark.circle", title: "Aucune modification", subtitle: subtitle)
            return
        }
        if filteredFiles.isEmpty {
            updateDiffHeader(files: [], single: nil)
            codeView.showEmpty(symbol: "line.3.horizontal.decrease.circle", title: "Aucun fichier correspondant",
                               subtitle: "Effacez le filtre pour voir les \(snapshot.files.count) fichiers modifiés.")
            return
        }

        switch selection {
        case .allFiles:
            updateDiffHeader(files: filteredFiles, single: nil)
            codeView.render(files: filteredFiles, mode: viewMode, includeFileHeaders: true, preserveScroll: preserveScroll)
        case .file(let path):
            if let file = filteredFiles.first(where: { $0.path == path }) {
                updateDiffHeader(files: [file], single: file)
                codeView.render(files: [file], mode: viewMode, includeFileHeaders: false, preserveScroll: preserveScroll)
            } else {
                updateDiffHeader(files: filteredFiles, single: nil)
                codeView.render(files: filteredFiles, mode: viewMode, includeFileHeaders: true, preserveScroll: preserveScroll)
            }
        }
    }

    private func updateDiffHeader(files: [GitDiffFile], single: GitDiffFile?) {
        let hasFiles = !files.isEmpty
        prevHunkButton.isEnabled = hasFiles
        nextHunkButton.isEnabled = hasFiles
        copyDiffButton.isEnabled = hasFiles

        if let file = single {
            fileStatusBadge.isHidden = false
            fileStatusBadge.stringValue = file.status.badge
            fileStatusBadge.textColor = GitDiffColors.statusColor(for: file.status)
            filePathLabel.stringValue = file.displayPath
            filePathLabel.toolTip = file.displayPath
            fileStatsLabel.attributedStringValue = formattedStats(additions: file.additions, deletions: file.deletions)
            fileStatsLabel.isHidden = file.additions == 0 && file.deletions == 0

            let canUnstage = scope == .staged || (scope == .all && file.hasStaged && !file.hasUnstaged)
            stageToggleButton.title = canUnstage ? "Désindexer" : "Indexer"
            stageToggleButton.isHidden = false
            openFileButton.isHidden = onOpenFile == nil || file.status == .deleted
        } else if !files.isEmpty {
            fileStatusBadge.isHidden = true
            filePathLabel.stringValue = "Toutes les modifications · \(files.count) \(files.count == 1 ? "fichier" : "fichiers")"
            filePathLabel.toolTip = snapshot?.repositoryRoot
            let adds = files.reduce(0) { $0 + $1.additions }
            let dels = files.reduce(0) { $0 + $1.deletions }
            fileStatsLabel.attributedStringValue = formattedStats(additions: adds, deletions: dels)
            fileStatsLabel.isHidden = adds == 0 && dels == 0
            stageToggleButton.isHidden = true
            openFileButton.isHidden = true
        } else {
            fileStatusBadge.isHidden = true
            filePathLabel.stringValue = snapshot?.branch ?? ""
            filePathLabel.toolTip = snapshot?.repositoryRoot
            fileStatsLabel.isHidden = true
            stageToggleButton.isHidden = true
            openFileButton.isHidden = true
        }
    }

    private func formattedStats(additions: Int, deletions: Int) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let font = WorkspaceTheme.mono(11, weight: .semibold)
        if additions > 0 {
            result.append(NSAttributedString(string: "+\(additions)", attributes: [.font: font, .foregroundColor: GitDiffColors.additionText]))
        }
        if additions > 0 && deletions > 0 {
            result.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        if deletions > 0 {
            result.append(NSAttributedString(string: "−\(deletions)", attributes: [.font: font, .foregroundColor: GitDiffColors.deletionText]))
        }
        return result
    }

    // MARK: - NSTableViewDataSource / Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        filteredFiles.count + (showsAllChangesRow ? 1 : 0)
    }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if showsAllChangesRow && row == 0 { return 32 }
        let idx = showsAllChangesRow ? row - 1 : row
        guard filteredFiles.indices.contains(idx) else { return 30 }
        return filteredFiles[idx].parentDirectory.isEmpty ? 30 : 40
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if showsAllChangesRow && row == 0 {
            return makeAllChangesCell()
        }
        let idx = showsAllChangesRow ? row - 1 : row
        guard filteredFiles.indices.contains(idx) else { return nil }
        return makeFileCell(filteredFiles[idx])
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !ignoringSelectionChange, let next = selection(forRow: fileTable.selectedRow) else { return }
        selection = next
        renderSelectedDiff(preserveScroll: false)
        publishState()
    }

    private func makeAllChangesCell() -> NSView {
        let cell = NSTableCellView()
        let icon = NSImageView()
        icon.image = WorkspaceTheme.symbol("plus.forwardslash.minus", size: 12, weight: .semibold, color: WorkspaceTheme.accent)
        let title = WorkspaceTheme.label("Tout (\(filteredFiles.count))", size: 12.5, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        let stats = NSTextField(labelWithAttributedString: formattedStats(
            additions: filteredFiles.reduce(0) { $0 + $1.additions },
            deletions: filteredFiles.reduce(0) { $0 + $1.deletions }
        ))
        stats.setContentHuggingPriority(.required, for: .horizontal)
        stats.setContentCompressionResistancePriority(.required, for: .horizontal)

        for view in [icon, title, stats] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            title.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: stats.leadingAnchor, constant: -6),
            stats.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            stats.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.setAccessibilityLabel("Toutes les modifications")
        return cell
    }

    private func makeFileCell(_ file: GitDiffFile) -> NSView {
        let cell = NSTableCellView()
        let badge = WorkspaceTheme.label(file.status.badge, size: 11, color: GitDiffColors.statusColor(for: file.status), weight: .bold)
        badge.font = WorkspaceTheme.mono(11, weight: .bold)
        badge.alignment = .center

        let name = WorkspaceTheme.label(file.fileName, size: 12.5, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle

        let stats = NSTextField(labelWithAttributedString: formattedStats(additions: file.additions, deletions: file.deletions))
        stats.setContentHuggingPriority(.required, for: .horizontal)
        stats.setContentCompressionResistancePriority(.required, for: .horizontal)

        let textStack = NSStackView(views: [name])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        if !file.parentDirectory.isEmpty {
            let folder = WorkspaceTheme.label(file.parentDirectory, size: 10.5, color: WorkspaceTheme.muted)
            folder.lineBreakMode = .byTruncatingHead
            textStack.addArrangedSubview(folder)
        }

        for view in [badge, textStack, stats] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 16),

            textStack.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 6),
            textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: stats.leadingAnchor, constant: -6),

            stats.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            stats.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.toolTip = "\(file.status.label): \(file.displayPath)"
        cell.setAccessibilityLabel("\(file.fileName), \(file.status.label)")
        return cell
    }

    // MARK: - Actions & Context Menu

    public func setScope(_ newScope: GitDiffScope) {
        guard scope != newScope else { return }
        scope = newScope
        refreshToken = UUID()
        updateScopeButtons()
        publishState()
        refreshNow(forceRender: true)
    }

    public func setViewMode(_ newMode: GitDiffViewMode) {
        guard viewMode != newMode else { return }
        viewMode = newMode
        updateModeButtons()
        publishState()
        renderSelectedDiff(preserveScroll: true)
    }

    public func selectFile(path: String?) {
        if let path, !path.isEmpty {
            selection = .file(path)
        } else {
            selection = .allFiles
        }
        rebuildFilteredFiles(preserveScroll: false)
        publishState()
    }

    @objc private func selectScope(_ sender: NSButton) {
        guard GitDiffScope.allCases.indices.contains(sender.tag) else { return }
        setScope(GitDiffScope.allCases[sender.tag])
    }

    @objc private func selectViewMode(_ sender: NSButton) {
        guard GitDiffViewMode.allCases.indices.contains(sender.tag) else { return }
        setViewMode(GitDiffViewMode.allCases[sender.tag])
    }

    @objc private func repoChanged() {
        guard let root = repoPopup.selectedItem?.representedObject as? String else { return }
        preferredRepoRoot = root
        refreshToken = UUID()
        selection = .allFiles
        publishState()
        refreshNow(forceRender: true)
    }

    @objc private func manualRefresh() {
        refreshNow(forceRender: true)
    }

    @objc private func previousHunk() {
        codeView.jumpToHunk(delta: -1)
    }

    @objc private func nextHunk() {
        codeView.jumpToHunk(delta: 1)
    }

    @objc private func toggleStageSelected() {
        guard let file = selectedFile else { return }
        let shouldUnstage = scope == .staged || (scope == .all && file.hasStaged && !file.hasUnstaged)
        if shouldUnstage { unstage(file) } else { stage(file) }
    }

    @objc private func openSelectedInExplorer() {
        guard let file = selectedFile, let root = snapshot?.repositoryRoot else { return }
        let fullPath = URL(fileURLWithPath: root).appendingPathComponent(file.path).path
        onOpenFile?(fullPath)
    }

    @objc private func copyCurrentDiff() {
        let text: String
        if let file = selectedFile {
            text = file.rawDiff
        } else {
            text = filteredFiles.map(\.rawDiff).filter { !$0.isEmpty }.joined(separator: "\n")
        }
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func contextMenu() -> NSMenu? {
        guard let file = selectedFile, let root = snapshot?.repositoryRoot else { return nil }
        let menu = NSMenu()
        if file.hasUnstaged {
            let item = menu.addItem(withTitle: "Indexer le fichier", action: #selector(contextStage), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "plus.circle", accessibilityDescription: nil)
        }
        if file.hasStaged {
            let item = menu.addItem(withTitle: "Désindexer le fichier", action: #selector(contextUnstage), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: nil)
        }
        menu.addItem(.separator())
        if onOpenFile != nil && file.status != .deleted {
            let open = menu.addItem(withTitle: "Ouvrir dans l’explorateur", action: #selector(openSelectedInExplorer), keyEquivalent: "")
            open.target = self
            open.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        }
        let copyPath = menu.addItem(withTitle: "Copier le chemin relatif", action: #selector(contextCopyPath), keyEquivalent: "")
        copyPath.target = self
        if service.connection == nil {
            let full = URL(fileURLWithPath: root).appendingPathComponent(file.path).path
            if FileManager.default.fileExists(atPath: full) {
                let reveal = menu.addItem(withTitle: "Afficher dans le Finder", action: #selector(contextRevealInFinder), keyEquivalent: "")
                reveal.target = self
            }
        }
        menu.addItem(.separator())
        let discard = menu.addItem(withTitle: file.status == .untracked ? "Placer dans la corbeille…" : "Abandonner les modifications…",
                                   action: #selector(contextDiscard), keyEquivalent: "")
        discard.target = self
        discard.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)
        return menu
    }

    @objc private func contextStage() {
        if let file = selectedFile { stage(file) }
    }

    @objc private func contextUnstage() {
        if let file = selectedFile { unstage(file) }
    }

    @objc private func contextCopyPath() {
        guard let file = selectedFile else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(file.path, forType: .string)
    }

    @objc private func contextRevealInFinder() {
        guard service.connection == nil, let file = selectedFile, let root = snapshot?.repositoryRoot else { return }
        let url = URL(fileURLWithPath: root).appendingPathComponent(file.path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func contextDiscard() {
        guard let file = selectedFile, let snapshot, let root = snapshot.repositoryRoot else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if file.status == .untracked {
            alert.messageText = "Placer « \(file.fileName) » dans la corbeille ?"
            alert.informativeText = "Ce fichier non suivi sera placé dans la corbeille."
            alert.addButton(withTitle: "Placer dans la corbeille")
        } else {
            alert.messageText = "Abandonner les modifications de « \(file.fileName) » ?"
            alert.informativeText = "Cette action est définitive."
            alert.addButton(withTitle: "Abandonner")
        }
        alert.addCancelButton()
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            runGitMutation { [service, scope] in
                try service.discard(file: file, scope: scope, hasHead: snapshot.hasHead, in: root)
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) }
        else { finish(alert.runModal()) }
    }

    private func stage(_ file: GitDiffFile) {
        guard let root = snapshot?.repositoryRoot else { return }
        runGitMutation { [service] in
            try service.stage(path: file.path, in: root)
        }
    }

    private func unstage(_ file: GitDiffFile) {
        guard let snapshot, let root = snapshot.repositoryRoot else { return }
        runGitMutation { [service] in
            try service.unstage(path: file.path, oldPath: file.oldPath, hasHead: snapshot.hasHead, in: root)
        }
    }

    private func runGitMutation(_ work: @escaping () throws -> Void) {
        queue.async { [weak self] in
            let result = Result(catching: work)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var errorMessage: String?
                if case .failure(let error) = result {
                    errorMessage = error.localizedDescription
                    showStatusError(error.localizedDescription)
                }
                refreshNow(forceRender: true, preservingError: errorMessage)
            }
        }
    }

    // MARK: - Filter & Split Delegate

    public func controlTextDidChange(_ obj: Notification) {
        rebuildFilteredFiles(preserveScroll: false)
    }

    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        150
    }

    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(150, splitView.bounds.width - 180)
    }

    public func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        let available = max(0, splitView.bounds.width - splitView.dividerThickness)
        let preferred = min(max(150, sidebar.frame.width), max(150, available - 180))
        let width = min(preferred, available)
        sidebar.frame = NSRect(x: 0, y: 0, width: width, height: splitView.bounds.height)
        diffArea.frame = NSRect(
            x: width + splitView.dividerThickness,
            y: 0,
            width: max(0, available - width),
            height: splitView.bounds.height
        )
    }

    private func publishState() {
        var next = state
        next.scope = scope
        next.viewMode = viewMode
        next.repositoryRoot = preferredRepoRoot
        switch selection {
        case .allFiles: next.selectedPath = nil
        case .file(let path): next.selectedPath = path
        }
        guard next != state else { return }
        state = next
        onState?(next)
    }
}

extension GitDiffView: DockFocusablePane {}
