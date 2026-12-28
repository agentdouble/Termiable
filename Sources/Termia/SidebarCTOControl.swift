import AppKit

/// Project row control attaching its folder to the open CTO: revealed on hover to add,
/// always lit once attached. The CTO's own folder shows a mark that cannot be clicked.
final class SidebarCTOControl: NSView {
    static let symbol = "point.3.connected.trianglepath.dotted"
    static let primarySymbol = "point.3.filled.connected.trianglepath.dotted"

    let button = WorkspaceButton(symbol: symbol, help: "")
    let primaryMark = NSImageView()
    var onToggle: (() -> Void)?
    /// `nil` while no CTO is open.
    var membership: CTOScopeMembership? { didSet { sync() } }
    var isRowHovered = false { didSet { sync() } }
    /// Set by a row too narrow to show it next to its other buttons.
    var givesWayToActions = false { didSet { if oldValue != givesWayToActions { sync() } } }

    /// Whether the control stays visible without the pointer.
    var isMarked: Bool { membership == .attached || membership == .primary }

    static func title(for membership: CTOScopeMembership) -> String {
        switch membership {
        case .none: return "Ajouter au CTO"
        case .attached: return "Retirer du CTO"
        case .primary: return "Dossier principal du CTO"
        }
    }

    init() {
        super.init(frame: .zero)
        button.target = self
        button.action = #selector(toggle)
        primaryMark.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        primaryMark.contentTintColor = WorkspaceTheme.accent
        for child in [button, primaryMark] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: leadingAnchor),
                child.trailingAnchor.constraint(equalTo: trailingAnchor),
                child.topAnchor.constraint(equalTo: topAnchor),
                child.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        sync()
    }

    required init?(coder: NSCoder) { nil }

    private func sync() {
        isHidden = membership == nil || givesWayToActions
        guard let membership else { return }
        let title = Self.title(for: membership)
        button.isHidden = membership == .primary
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.emphasized = membership == .attached
        button.alphaValue = isMarked || isRowHovered ? 1 : 0
        primaryMark.isHidden = membership != .primary
        if membership == .primary, primaryMark.image == nil {
            primaryMark.image = NSImage(systemSymbolName: Self.primarySymbol, accessibilityDescription: title)
            primaryMark.toolTip = title
        }
    }

    @objc private func toggle() { onToggle?() }
}
