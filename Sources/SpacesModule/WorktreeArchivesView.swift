import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel
import AppKit

public final class WorktreeArchivesView: NSStackView {
    public var onRefresh: ((@escaping ([WorktreeArchiveInfo]) -> Void) -> Void)?
    public var onEmpty: (([UUID], @escaping (String?) -> Void) -> Void)?
    public var onOpenFolder: (() -> Void)?
    private let summary = WorkspaceTheme.label("", size: 13)
    private let status = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let open = WorkspaceButton(symbol: "folder", help: "Open Local Archives", title: "Open Local Folder")
    private let empty = WorkspaceButton("Empty Archives…")
    private var entries: [WorktreeArchiveInfo] = []
    private var generation = 0

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical; alignment = .leading
        open.target = self; open.action = #selector(openFolder)
        empty.target = self; empty.action = #selector(confirmEmpty)
        status.lineBreakMode = .byWordWrapping; status.maximumNumberOfLines = 5
        let actions = NSStackView(views: [open, empty]); actions.spacing = 8
        let section = SettingsLayout.section("Archived worktrees", rows: [
            SettingsLayout.wide(summary), SettingsLayout.wide(actions),
        ], footer: status)
        addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        empty.isEnabled = false
    }

    public required init?(coder: NSCoder) { nil }

    public func refresh() {
        generation += 1
        let request = generation
        summary.stringValue = "Loading…"; empty.isEnabled = false
        onRefresh? { [weak self] entries in
            guard let self, generation == request else { return }
            self.entries = entries
            let size = ByteCountFormatter.string(fromByteCount: entries.reduce(0) { $0 + $1.bytes }, countStyle: .file)
            summary.stringValue = "\(entries.count) \(entries.count == 1 ? "worktree" : "worktrees") · \(size)"
            empty.isEnabled = entries.contains { $0.canRemove }
            status.stringValue = entries.compactMap(\.issue).joined(separator: "\n")
            status.textColor = entries.contains { $0.issue != nil } ? WorkspaceTheme.attention : WorkspaceTheme.muted
        }
    }

    @objc private func openFolder() { onOpenFolder?() }

    @objc private func confirmEmpty() {
        guard let window, window.attachedSheet == nil else { return }
        let removable = entries.filter(\.canRemove)
        guard !removable.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Empty worktree archives?"
        let bytes = ByteCountFormatter.string(fromByteCount: removable.reduce(0) { $0 + $1.bytes }, countStyle: .file)
        let dirty = removable.filter(\.hasChanges).count
        let names = removable.prefix(6).map { "• \($0.entry.name)" }.joined(separator: "\n")
        let remainder = removable.count > 6 ? "\n… and \(removable.count - 6) more" : ""
        alert.informativeText = "This permanently deletes \(removable.count) archived worktree folders (\(bytes)), including uncommitted and untracked files. Git branches are kept."
            + (dirty > 0 ? "\n\(dirty) contain uncommitted changes." : "") + "\n\n" + names + remainder
        let button = alert.addButton(withTitle: "Empty Archives")
        button.hasDestructiveAction = true; button.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            empty.isEnabled = false
            status.stringValue = "Emptying…"
            onEmpty?(removable.map { $0.entry.id }) { [weak self] error in
                guard let self else { return }
                refresh()
                if let error {
                    let failure = NSAlert()
                    failure.messageText = "Couldn’t finish emptying archives"
                    failure.informativeText = error
                    if window.attachedSheet == nil { failure.beginSheetModal(for: window) }
                }
            }
        }
    }
}
