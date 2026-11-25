import AppKit

final class PullRequestsSheet: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let project: GitHubPullRequests.Project
    private let executable: URL?
    private let table = NSTableView()
    private let listScroll = NSScrollView()
    private let detail = NSView()
    private let title = NSTextField(wrappingLabelWithString: "")
    private let descriptionScroll = NSTextView.scrollableTextView()
    private let diffScroll = NSTextView.scrollableTextView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let action = NSButton(title: "Refresh", target: nil, action: nil)
    private let closeButton = NSButton(title: "Close", target: nil, action: nil)
    private var rows: [GitHubPullRequests.Summary] = []
    private var client: GitHubPullRequests?
    private var request: UUID?
    private var retry: (() -> Void)?

    init(project: GitHubPullRequests.Project, executable: URL?, size: NSSize) {
        self.project = project
        self.executable = executable
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Pull Requests"
        window.isReleasedWhenClosed = false
        super.init(window: window)

        let content = window.contentView!
        let heading = NSTextField(labelWithString: "Pull Requests")
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        configureList()
        configureDetail()
        message.textColor = .secondaryLabelColor
        action.target = self
        action.action = #selector(performRetry)
        closeButton.target = self
        closeButton.action = #selector(dismissSheet)
        closeButton.keyEquivalent = "\u{1b}"

        for view in [heading, listScroll, detail, message, action, closeButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            listScroll.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            listScroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 12),
            listScroll.bottomAnchor.constraint(equalTo: closeButton.topAnchor, constant: -14),
            listScroll.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: 0.33),
            detail.leadingAnchor.constraint(equalTo: listScroll.trailingAnchor, constant: 16),
            detail.trailingAnchor.constraint(equalTo: closeButton.trailingAnchor),
            detail.topAnchor.constraint(equalTo: listScroll.topAnchor),
            detail.bottomAnchor.constraint(equalTo: listScroll.bottomAnchor),
            message.centerYAnchor.constraint(equalTo: listScroll.centerYAnchor),
            message.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            closeButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            closeButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            action.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            action.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func present(on parent: NSWindow, completion: @escaping () -> Void) {
        guard let window else { return }
        parent.beginSheet(window) { [self] _ in
            invalidate()
            completion()
        }
        load()
    }

    private func configureList() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("pull-request"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = 25
        table.dataSource = self
        table.delegate = self
        table.identifier = NSUserInterfaceItemIdentifier("pull-request-list")
        table.setAccessibilityIdentifier("pull-request-list")
        table.setAccessibilityLabel("Open pull requests")
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.borderType = .bezelBorder
    }

    private func configureDetail() {
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.maximumNumberOfLines = 2
        let descriptionLabel = NSTextField(labelWithString: "Description")
        let diffLabel = NSTextField(labelWithString: "Diff")
        configureText(descriptionScroll, identifier: "pull-request-description", label: "Description",
                      font: .systemFont(ofSize: 13))
        configureText(diffScroll, identifier: "pull-request-diff", label: "Diff",
                      font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        for view in [title, descriptionLabel, descriptionScroll, diffLabel, diffScroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            detail.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            title.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            title.topAnchor.constraint(equalTo: detail.topAnchor),
            descriptionLabel.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            descriptionLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            descriptionScroll.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            descriptionScroll.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            descriptionScroll.topAnchor.constraint(equalTo: descriptionLabel.bottomAnchor, constant: 4),
            descriptionScroll.heightAnchor.constraint(equalTo: detail.heightAnchor, multiplier: 0.26),
            diffLabel.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            diffLabel.topAnchor.constraint(equalTo: descriptionScroll.bottomAnchor, constant: 10),
            diffScroll.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            diffScroll.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            diffScroll.topAnchor.constraint(equalTo: diffLabel.bottomAnchor, constant: 4),
            diffScroll.bottomAnchor.constraint(equalTo: detail.bottomAnchor),
        ])
    }

    private func configureText(_ scroll: NSScrollView, identifier: String, label: String, font: NSFont) {
        let text = scroll.documentView as! NSTextView
        text.identifier = NSUserInterfaceItemIdentifier(identifier)
        text.setAccessibilityIdentifier(identifier)
        text.setAccessibilityLabel(label)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.font = font
        text.textContainerInset = NSSize(width: 6, height: 6)
        scroll.borderType = .bezelBorder
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = rows[row]
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: item.label)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = item.isDraft ? "\(item.label) (Draft)" : item.label
        if item.isDraft { label.setAccessibilityHelp("Draft") }
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard let client, rows.indices.contains(row) else {
            invalidate()
            detail.isHidden = true
            if !rows.isEmpty { showMessage("Select a pull request.") }
            return
        }
        loadDetail(rows[row], client: client)
    }

    private func load() {
        client = nil
        rows = []
        table.deselectAll(nil)
        table.reloadData()
        listScroll.isHidden = true
        detail.isHidden = true
        showMessage("Loading pull requests…")
        let token = UUID()
        request = token
        background(token, work: { [project, executable] in
            let client = GitHubPullRequests(repository: try project.repository(), executable: executable)
            return (client, try client.list())
        }) { sheet, result in
            switch result {
            case .success(let (client, rows)):
                sheet.client = client
                sheet.rows = rows
                sheet.table.reloadData()
                sheet.listScroll.isHidden = rows.isEmpty
                if rows.isEmpty {
                    sheet.showMessage("No open pull requests.", actionTitle: "Refresh") { [weak sheet] in sheet?.load() }
                } else {
                    sheet.showMessage("Select a pull request.")
                    sheet.window?.makeFirstResponder(sheet.table)
                }
            case .failure(let error):
                let checkOrigin = (error as? GitHubPullRequests.Failure) == .unsupportedRepository
                sheet.showMessage(error.localizedDescription, actionTitle: checkOrigin ? "Check Again" : "Retry") { [weak sheet] in
                    sheet?.load()
                }
            }
        }
    }

    private func loadDetail(_ row: GitHubPullRequests.Summary, client: GitHubPullRequests) {
        showMessage("")
        detail.isHidden = false
        updateTitle(row.title, for: row)
        setText("Loading description…", in: descriptionScroll)
        setText("Loading diff…", in: diffScroll)
        let token = UUID()
        request = token
        background(token, work: { try client.detail(row.number) }) { sheet, result in
            switch result {
            case .success(let detail):
                sheet.updateTitle(detail.title, for: row)
                sheet.setText(detail.body.isEmpty ? "No description." : detail.body, in: sheet.descriptionScroll)
                sheet.loadDiff(row, client: client, token: token)
            case .failure(let error):
                sheet.setText(error.localizedDescription, in: sheet.descriptionScroll)
                sheet.setText("", in: sheet.diffScroll)
                sheet.setRetry("Retry") { [weak sheet] in sheet?.loadDetail(row, client: client) }
            }
        }
    }

    private func loadDiff(_ row: GitHubPullRequests.Summary, client: GitHubPullRequests, token: UUID) {
        background(token, work: { try client.diff(row.number) }) { sheet, result in
            switch result {
            case .success(let diff):
                sheet.setText(diff.isEmpty ? "No changes." : diff, in: sheet.diffScroll)
            case .failure(let error):
                sheet.setText(error.localizedDescription, in: sheet.diffScroll)
                sheet.setRetry("Retry") { [weak sheet] in
                    guard let sheet else { return }
                    sheet.setRetry()
                    sheet.setText("Loading diff…", in: sheet.diffScroll)
                    sheet.loadDiff(row, client: client, token: token)
                }
            }
        }
    }

    private func updateTitle(_ value: String, for row: GitHubPullRequests.Summary) {
        title.stringValue = "#\(row.number) \(value)" + (row.isDraft ? " (Draft)" : "")
    }

    private func setText(_ value: String, in scroll: NSScrollView) {
        guard let text = scroll.documentView as? NSTextView else { return }
        text.string = value
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func showMessage(_ text: String, actionTitle: String? = nil, retry: (() -> Void)? = nil) {
        message.stringValue = text
        message.isHidden = text.isEmpty
        setRetry(actionTitle, retry: retry)
    }

    private func setRetry(_ title: String? = nil, retry: (() -> Void)? = nil) {
        self.retry = retry
        action.title = title ?? ""
        action.isHidden = title == nil
    }

    private func background<T>(_ token: UUID, work: @escaping () throws -> T,
                               apply: @escaping (PullRequestsSheet, Result<T, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result(catching: work)
            DispatchQueue.main.async { [weak self] in
                guard let self, request == token, window?.sheetParent != nil else { return }
                apply(self, result)
            }
        }
    }

    private func invalidate() {
        request = nil
        retry = nil
    }

    @objc private func performRetry() { retry?() }

    @objc private func dismissSheet() {
        invalidate()
        if let window { window.sheetParent?.endSheet(window) }
    }
}
