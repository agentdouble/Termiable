import AppUI
import AppKit

/// A native directory picker whose filesystem operations all run over SSH.
public final class RemoteFolderPicker: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let connection: SSHConnection
    private let path = NSTextField()
    private let table = NSTableView()
    private let status = NSTextField(labelWithString: "")
    private let choose = NSButton(title: "Ajouter le projet", target: nil, action: nil)
    private let queue = DispatchQueue(label: "Mimpli.SSH.Folders", qos: .userInitiated)
    private let loadFolders: (SSHConnection, String, SubprocessCancellation) throws -> RemoteFolder
    private var folder: RemoteFolder?
    private var request = UUID()
    private var activeCancellation: SubprocessCancellation?
    public var onChoose: ((String) -> Void)?
    public var onClose: (() -> Void)?

    public init(
        connection: SSHConnection,
        loadFolders: @escaping (SSHConnection, String, SubprocessCancellation) throws -> RemoteFolder = {
            try RemoteExecution.folders($0, at: $1, cancellation: $2)
        }
    ) {
        self.connection = connection
        self.loadFolders = loadFolders
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = connection.name
        window.isReleasedWhenClosed = false
        super.init(window: window)
        let up = NSButton(title: "↑", target: self, action: #selector(goUp))
        up.setAccessibilityLabel("Dossier parent")
        path.target = self; path.action = #selector(goToPath)
        path.setAccessibilityLabel("Chemin du dossier distant")
        let go = NSButton(title: "Go", target: self, action: #selector(goToPath))
        let navigation = NSStackView(views: [up, path, go])
        navigation.spacing = 8
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 28
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(openFolder)
        table.setAccessibilityLabel("Dossiers distants")
        scroll.documentView = table
        let cancel = NSButton(title: "Annuler", target: self, action: #selector(cancelPicker))
        cancel.keyEquivalent = "\u{1b}"
        choose.target = self; choose.action = #selector(chooseFolder)
        choose.keyEquivalent = "\r"
        status.lineBreakMode = .byTruncatingTail
        status.font = .systemFont(ofSize: 11)
        let footer = NSStackView(views: [status, cancel, choose])
        footer.spacing = 10
        let stack = NSStackView(views: [navigation, scroll, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor, constant: -16),
            navigation.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        path.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        load(connection.projectsRoot)
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        activeCancellation?.cancel()
    }

    public func present(on parent: NSWindow) { if let window { parent.beginSheet(window) } }

    public func numberOfRows(in tableView: NSTableView) -> Int { folder?.directories.count ?? 0 }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let entry = folder?.directories[row] else { return nil }
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: entry.name)
        label.frame = NSRect(x: 10, y: 4, width: max(20, tableView.bounds.width - 20), height: 20)
        label.autoresizingMask = [.width]
        cell.textField = label; cell.addSubview(label)
        return cell
    }

    private func load(_ value: String) {
        activeCancellation?.cancel()
        let token = UUID()
        let cancellation = SubprocessCancellation()
        request = token
        activeCancellation = cancellation
        path.stringValue = value
        choose.isEnabled = false
        status.stringValue = "Connexion…"
        let loader = loadFolders
        queue.async { [weak self, connection] in
            let result = Result { try loader(connection, value, cancellation) }
            DispatchQueue.main.async { [weak self] in
                guard let self, request == token else { return }
                self.activeCancellation = nil
                switch result {
                case .success(let value):
                    folder = value; path.stringValue = value.path
                    table.reloadData(); table.deselectAll(nil)
                    choose.isEnabled = true; status.stringValue = ""
                case .failure(let error):
                    if let remote = error as? RemoteFailure, remote.isCancelled { return }
                    status.stringValue = error.localizedDescription
                }
            }
        }
    }

    @objc private func goToPath() { load(path.stringValue) }
    @objc private func goUp() {
        if let folder { load(URL(fileURLWithPath: folder.path).deletingLastPathComponent().path) }
    }
    @objc private func openFolder() {
        if table.clickedRow >= 0, let entry = folder?.directories[table.clickedRow] { load(entry.path) }
    }
    @objc private func chooseFolder() {
        guard let folder else { return }
        let selected = table.selectedRow >= 0 ? folder.directories[table.selectedRow].path : folder.path
        finish(); onChoose?(selected)
    }
    @objc private func cancelPicker() { finish() }
    public func cancel() { finish() }
    private func finish() {
        request = UUID()
        activeCancellation?.cancel()
        activeCancellation = nil
        if let window { window.sheetParent?.endSheet(window); window.orderOut(nil) }
        onClose?()
    }
}
