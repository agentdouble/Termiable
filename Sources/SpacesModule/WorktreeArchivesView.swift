import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import AppKit

/// One settings row: the folders kept after their session was deleted.
public final class WorktreeArchivesView: NSStackView {
    public var onRefresh: ((@escaping ([WorktreeArchiveInfo]) -> Void) -> Void)?
    public var onEmpty: (([UUID], @escaping (String?) -> Void) -> Void)?
    public var onOpenFolder: (() -> Void)?
    private let status = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private let open = WorkspaceButton("Ouvrir dans le Finder")
    private let empty = WorkspaceButton("Vider…")
    private var entries: [WorktreeArchiveInfo] = []
    private var generation = 0
    private var statusRow: NSView?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical; alignment = .leading; spacing = 0
        detachesHiddenViews = true
        open.target = self; open.action = #selector(openFolder)
        empty.target = self; empty.action = #selector(confirmEmpty)
        status.lineBreakMode = .byWordWrapping; status.maximumNumberOfLines = 5
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [open, empty]); actions.spacing = 8
        let row = SettingsLayout.row("Worktrees archivés", actions)
        let details = SettingsLayout.wide(status, verticalInset: 0)
        statusRow = details
        for view in [row, details] {
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        edgeInsets.bottom = 0
        show("")
        empty.isEnabled = false
    }

    public required init?(coder: NSCoder) { nil }

    public func refresh() {
        generation += 1
        let request = generation
        empty.isEnabled = false
        onRefresh? { [weak self] entries in
            guard let self, generation == request else { return }
            self.entries = entries
            empty.isEnabled = entries.contains { $0.canRemove }
            show(entries.compactMap(\.issue).joined(separator: "\n"), isIssue: true)
        }
    }

    /// Only problems and work in progress take a second line.
    private func show(_ message: String, isIssue: Bool = false) {
        status.stringValue = message
        status.textColor = isIssue ? WorkspaceTheme.attention : WorkspaceTheme.muted
        statusRow?.isHidden = message.isEmpty
    }

    @objc private func openFolder() { onOpenFolder?() }

    @objc private func confirmEmpty() {
        guard let window, window.attachedSheet == nil else { return }
        let removable = entries.filter(\.canRemove)
        guard !removable.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Supprimer les worktrees archivés ?"
        let bytes = ByteCountFormatter.string(fromByteCount: removable.reduce(0) { $0 + $1.bytes }, countStyle: .file)
        let dirty = removable.filter(\.hasChanges).count
        let names = removable.prefix(6).map { "• \($0.entry.name)" }.joined(separator: "\n")
        let remainder = removable.count > 6 ? "\n… et \(removable.count - 6) de plus" : ""
        alert.informativeText = (removable.count == 1
            ? "Le dossier archivé (\(bytes)) sera supprimé définitivement"
            : "Les \(removable.count) dossiers archivés (\(bytes)) seront supprimés définitivement")
            + ", y compris les fichiers non validés ou non suivis. Les branches Git sont conservées."
            + (dirty > 0 ? "\nModifications non validées : \(dirty) \(dirty == 1 ? "dossier" : "dossiers")." : "") + "\n\n" + names + remainder
        let button = alert.addButton(withTitle: "Supprimer définitivement")
        button.hasDestructiveAction = true; button.keyEquivalent = ""
        alert.addButton(withTitle: "Annuler")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            empty.isEnabled = false
            show("Suppression en cours…")
            onEmpty?(removable.map { $0.entry.id }) { [weak self] error in
                guard let self else { return }
                refresh()
                if let error {
                    let failure = NSAlert()
                    failure.messageText = "Certains worktrees archivés n’ont pas pu être supprimés"
                    failure.informativeText = error
                    if window.attachedSheet == nil { failure.beginSheetModal(for: window) }
                }
            }
        }
    }
}
