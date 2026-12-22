import AppUI
import RemoteSSH
import AppKit

public final class ExplorerOutlineView: NSOutlineView {
    public var onOpen: ((Bool) -> Void)?
    public var onRename: (() -> Void)?
    public var onTrash: (() -> Void)?
    public var makeMenu: (() -> NSMenu)?
    public override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return makeMenu?()
    }
    public override func keyDown(with event: NSEvent) {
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

public final class ExplorerFileTab: NSView {
    public let preview: Bool
    public let dirty: Bool
    public var onSelect: (() -> Void)?
    public var onPin: (() -> Void)?
    public var onClose: (() -> Void)?
    public init(document: ExplorerDocument, selected: Bool) {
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
        let close = WorkspaceButton(symbol: dirty ? "circle.fill" : "xmark", help: "Fermer \(title.title)", symbolSize: dirty ? 7 : 10)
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
    public required init?(coder: NSCoder) { nil }
    @objc public func selectTab() { onSelect?() }
    @objc public func closeTab() { onClose?() }
}
public final class ExplorerTabButton: NSButton {
    public var onDouble: (() -> Void)?
    public override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDouble?() } else { super.mouseDown(with: event) }
    }
}
