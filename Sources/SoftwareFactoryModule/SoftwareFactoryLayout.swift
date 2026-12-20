import AppUI
import RemoteSSH
import KanbanModule
import AppKit

/// Shared AppKit layout primitives for SoftwareFactory Hub sections.
/// Ensures long dynamic labels wrap or truncate instead of expanding cards
/// and pushing right-aligned controls off-screen.
public enum SFLayout {
    public static func singleLineLabel(
        _ value: String,
        size: CGFloat = 12,
        color: NSColor = WorkspaceTheme.text,
        weight: NSFont.Weight = .regular,
        compressionPriority: NSLayoutConstraint.Priority = .defaultLow
    ) -> NSTextField {
        let field = WorkspaceTheme.label(value, size: size, color: color, weight: weight)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.cell?.wraps = false
        field.cell?.isScrollable = false
        field.setContentCompressionResistancePriority(compressionPriority, for: .horizontal)
        return field
    }

    public static func badgeLabel(
        _ value: String,
        size: CGFloat = 10.5,
        color: NSColor,
        weight: NSFont.Weight = .semibold
    ) -> NSTextField {
        let field = WorkspaceTheme.label(value, size: size, color: color, weight: weight)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.maximumNumberOfLines = 1
        field.setContentHuggingPriority(.required, for: .horizontal)
        field.setContentCompressionResistancePriority(.required, for: .horizontal)
        return field
    }

    public static func wrappingLabel(
        _ value: String,
        size: CGFloat = 11.5,
        color: NSColor = WorkspaceTheme.muted,
        weight: NSFont.Weight = .regular,
        maxLines: Int = 2
    ) -> NSTextField {
        let field = WorkspaceTheme.label(value, size: size, color: color, weight: weight)
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        field.cell?.truncatesLastVisibleLine = true
        field.maximumNumberOfLines = maxLines
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        return field
    }

    /// Vertical stack of text lines where every arranged subview stays bounded
    /// to the column width so wrapping and truncation work deterministically.
    public static func textColumn(_ views: [NSView], spacing: CGFloat = 3) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in views {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    /// Horizontal header line combining a fixed-width badge with a truncating title.
    public static func badgeTitleRow(badge: NSView, title: NSView, spacing: CGFloat = 8) -> NSView {
        let row = NSView()
        badge.translatesAutoresizingMaskIntoConstraints = false
        title.translatesAutoresizingMaskIntoConstraints = false
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addSubview(badge)
        row.addSubview(title)

        let compactHeight = row.heightAnchor.constraint(equalToConstant: 0)
        compactHeight.priority = NSLayoutConstraint.Priority(200)
        NSLayoutConstraint.activate([
            compactHeight,
            badge.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            badge.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            badge.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            badge.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),

            title.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: spacing),
            title.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            title.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            title.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
        ])
        return row
    }

    /// Horizontal row with leading content and optional right-aligned trailing controls.
    /// When `stretchLeading` is true, `leading` receives the exact remaining width so
    /// multi-line labels wrap cleanly without overflowing the card.
    public static func splitRow(
        leading: NSView,
        trailing: NSView? = nil,
        spacing: CGFloat = 12,
        stretchLeading: Bool = true
    ) -> NSView {
        let container = NSView()
        leading.translatesAutoresizingMaskIntoConstraints = false
        if stretchLeading {
            leading.setContentHuggingPriority(.defaultLow, for: .horizontal)
            leading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        container.addSubview(leading)

        let compactHeight = container.heightAnchor.constraint(equalToConstant: 0)
        compactHeight.priority = NSLayoutConstraint.Priority(200)

        if let trailing {
            trailing.translatesAutoresizingMaskIntoConstraints = false
            trailing.setContentHuggingPriority(.required, for: .horizontal)
            trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
            container.addSubview(trailing)

            let gapConstraint = stretchLeading
                ? leading.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -spacing)
                : leading.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -spacing)

            NSLayoutConstraint.activate([
                compactHeight,
                leading.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                leading.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                leading.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor),
                leading.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),
                gapConstraint,

                trailing.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                trailing.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                trailing.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor),
                trailing.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                leading.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                leading.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                leading.topAnchor.constraint(equalTo: container.topAnchor),
                leading.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
        return container
    }

    public static func actionCluster(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in views {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        return stack
    }
}
