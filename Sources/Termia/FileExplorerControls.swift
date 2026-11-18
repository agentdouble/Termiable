import AppKit

final class ExplorerOutlineView: NSOutlineView {
    var onOpen: ((Bool) -> Void)?
    var onRename: (() -> Void)?
    var onTrash: (() -> Void)?
    var makeMenu: (() -> NSMenu)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return makeMenu?()
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onOpen?(true)
        case 96: onRename?()
        case 51 where event.modifierFlags.contains(.command): onTrash?()
        default:
            super.keyDown(with: event)
            if [125, 126].contains(event.keyCode) { onOpen?(false) }
        }
    }
}

final class ExplorerFileTab: NSView {
    let preview: Bool
    let dirty: Bool
    var onSelect: (() -> Void)?
    var onPin: (() -> Void)?
    var onClose: (() -> Void)?
    init(document: ExplorerDocument, selected: Bool) {
        preview = document.preview
        dirty = document.dirty
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        WorkspaceTheme.fill(self, color: selected ? WorkspaceTheme.canvas : WorkspaceTheme.sidebar)
        let title = ExplorerTabButton(title: URL(fileURLWithPath: document.path).lastPathComponent, target: self, action: #selector(selectTab))
        title.onDouble = { [weak self] in self?.onPin?() }
        title.isBordered = false; title.contentTintColor = selected ? WorkspaceTheme.text : WorkspaceTheme.muted
        title.font = preview ? NSFontManager.shared.convert(WorkspaceTheme.ui(12), toHaveTrait: .italicFontMask) : WorkspaceTheme.ui(12)
        title.image = FileExplorerView.icon(ExplorerEntry(path: document.path, name: title.title, directory: false))
        title.imagePosition = .imageLeading; title.imageScaling = .scaleProportionallyDown
        title.cell?.lineBreakMode = .byTruncatingMiddle
        title.toolTip = document.path; title.setAccessibilityLabel(title.title)
        let close = WorkspaceButton(symbol: dirty ? "circle.fill" : "xmark", help: "Close \(title.title)", symbolSize: dirty ? 7 : 10)
        close.target = self; close.action = #selector(closeTab)
        for view in [title, close] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: min(240, max(140, title.intrinsicContentSize.width + 48))), heightAnchor.constraint(equalToConstant: 36),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), title.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -2),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 24), close.heightAnchor.constraint(equalToConstant: 24),
        ])
    }
    required init?(coder: NSCoder) { nil }
    @objc func selectTab() { onSelect?() }
    @objc func closeTab() { onClose?() }
}
final class ExplorerTabButton: NSButton {
    var onDouble: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDouble?() } else { super.mouseDown(with: event) }
    }
}
