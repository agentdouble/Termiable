import AppUI
import AgentsCore
import AppKit

/// Owns the native split layout. The sessions supply and keep their own terminal views.
public final class TerminalSplitView: NSView, NSMenuItemValidation {
    private var slots: [UUID: TerminalSlot] = [:]
    public private(set) var activeID: UUID
    public var onSplit: ((UUID, TerminalSplitDirection) -> Void)?
    public var onClosePane: ((UUID) -> Void)?
    public var onActivePaneChanged: ((UUID) -> Void)?
    public var onPaneFocused: ((UUID) -> Void)?
    private var pendingFractions: [Double]?

    public init(id: UUID, terminal: TerminalView) {
        activeID = id
        super.init(frame: .zero)
        clipsToBounds = true
        let slot = TerminalSlot(id: id, number: 1, terminal: terminal)
        slot.autoresizingMask = [.width, .height]
        addSubview(slot)
        slots[id] = slot
        mountTerminals()
    }

    public required init?(coder: NSCoder) { nil }

    public var snapshot: TerminalLayoutSnapshot {
        func describe(_ view: NSView) -> TerminalLayoutSnapshot {
            if let slot = view as? TerminalSlot { return .pane(slot.id) }
            let split = view as! TerminalDivider
            return .split(split.isVertical ? .right : .down,
                          describe(split.arrangedSubviews[0]), describe(split.arrangedSubviews[1]))
        }
        return describe(subviews[0])
    }

    public var dividerFractions: [Double] {
        if let pendingFractions { return pendingFractions }
        func collect(_ view: NSView) -> [Double] {
            guard let split = view as? TerminalDivider else { return [] }
            let first = split.arrangedSubviews[0]
            let available = split.extent - split.dividerThickness
            let extent = split.isVertical ? first.frame.width : first.frame.height
            return [available > 0 ? Double(extent / available) : 0.5]
                + split.arrangedSubviews.flatMap { collect($0) }
        }
        return collect(subviews[0])
    }

    public override func layout() {
        super.layout()
        if let root = subviews.first, root.frame != bounds {
            root.frame = bounds
        }
        guard let fractions = pendingFractions, bounds.width > 0, bounds.height > 0 else { return }
        pendingFractions = nil
        var index = 0
        func apply(_ view: NSView) {
            guard let split = view as? TerminalDivider else { return }
            let fraction = index < fractions.count && fractions[index].isFinite ? fractions[index] : 0.5
            index += 1
            split.adjustSubviews()
            split.setPosition(CGFloat(min(1, max(0, fraction))) * max(0, split.extent - split.dividerThickness), ofDividerAt: 0)
            split.arrangedSubviews.forEach { apply($0) }
        }
        apply(subviews[0])
    }

    public func restore(_ snapshot: TerminalLayoutSnapshot,
                        active: UUID,
                        fractions: [Double]? = nil,
                        paneResolver: (UUID) -> (number: Int, view: TerminalView)?) {
        func populate(_ snapshot: TerminalLayoutSnapshot) {
            guard case .split(let direction, let first, let second) = snapshot,
                  let resolved = paneResolver(second.firstPane) else { return }
            _ = split(first.firstPane, direction: direction, adding: second.firstPane,
                      number: resolved.number, terminal: resolved.view)
            populate(first)
            populate(second)
        }
        populate(snapshot)
        focus(active)
        pendingFractions = fractions
        needsLayout = true
    }

    @discardableResult
    public func split(_ sourceID: UUID, direction: TerminalSplitDirection,
               adding id: UUID, number: Int, terminal: TerminalView) -> Bool {
        guard let source = slots[sourceID], source.superview != nil, slots[id] == nil else { return false }
        pendingFractions = nil
        let branch = TerminalDivider(frame: source.frame, direction: direction)
        let newSlot = TerminalSlot(id: id, number: number, terminal: terminal)
        newSlot.autoresizingMask = [.width, .height]

        replace(source, with: branch)
        source.frame = branch.bounds
        newSlot.frame = branch.bounds
        branch.addArrangedSubview(source)
        branch.addArrangedSubview(newSlot)
        branch.adjustSubviews()
        if branch.extent > branch.dividerThickness {
            branch.setPosition((branch.extent - branch.dividerThickness) / 2, ofDividerAt: 0)
        }
        slots[id] = newSlot
        mountTerminals()
        focus(id)
        return true
    }

    public func replaceTerminal(_ terminal: TerminalView, in id: UUID) {
        guard let slot = slots[id] else { return }
        if slot.terminal.superview === slot { slot.terminal.removeFromSuperview() }
        slot.terminal = terminal
        mount(slot)
    }

    public func removePane(_ id: UUID) {
        guard let slot = slots[id], let branch = slot.superview as? TerminalDivider,
              let sibling = branch.arrangedSubviews.first(where: { $0 !== slot }) else { return }
        pendingFractions = nil
        let wasActive = activeID == id
        let focused = window?.firstResponder as? TerminalView
        sibling.removeFromSuperview()
        replace(branch, with: sibling)
        slots.removeValue(forKey: id)
        if wasActive, let neighbor = firstSlot(in: sibling) {
            if focused === slot.terminal { focus(neighbor.id) }
            else { activate(neighbor) }
        } else if let focused, slots[activeID]?.terminal === focused {
            focus()
        }
        for slot in slots.values where slot.terminal.superview === slot { label(slot) }
        slots[activeID]?.highlight(slots.count > 1)
    }

    /// The Agents tab may temporarily display the same terminal in a card.
    public func mountTerminals() {
        for slot in slots.values { mount(slot) }
        slots[activeID]?.highlight(slots.count > 1)
    }

    public func focus(_ id: UUID? = nil) {
        guard let slot = slots[id ?? activeID] else { return }
        activate(slot)
        if slot.terminal.superview === slot { window?.makeFirstResponder(slot.terminal) }
    }

    public func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Diviser à droite", action: #selector(splitRight(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Diviser en bas", action: #selector(splitDown(_:)), keyEquivalent: "").target = self
        if slots.count > 1 {
            menu.addItem(.separator())
            menu.addItem(withTitle: "Fermer le panneau", action: #selector(closePane(_:)), keyEquivalent: "").target = self
        }
        return menu
    }

    @objc public func splitRight(_ sender: Any?) { onSplit?(activeID, .right) }
    @objc public func splitDown(_ sender: Any?) { onSplit?(activeID, .down) }
    @objc public func closePane(_ sender: Any?) {
        if slots.count > 1 { onClosePane?(activeID) }
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(closePane(_:)) ? slots.count > 1 : onSplit != nil
    }

    private func mount(_ slot: TerminalSlot) {
        let terminal = slot.terminal
        label(slot)
        guard terminal.superview !== slot else { return }
        terminal.removeFromSuperview()
        terminal.translatesAutoresizingMaskIntoConstraints = true
        terminal.frame = slot.bounds
        terminal.autoresizingMask = [.width, .height]
        terminal.onFocusChanged = { [weak self, weak slot] focused in
            if focused, let slot { self?.activate(slot) }
        }
        slot.addSubview(terminal)
        terminal.needsDisplay = true
    }

    private func activate(_ slot: TerminalSlot) {
        let changed = activeID != slot.id
        if changed { slots[activeID]?.highlight(false) }
        activeID = slot.id
        slot.highlight(slots.count > 1)
        if changed { onActivePaneChanged?(slot.id) }
        onPaneFocused?(slot.id)
    }

    private func label(_ slot: TerminalSlot) {
        slot.terminal.setAccessibilityLabel(slots.count > 1 ? "Panneau de terminal \(slot.number)" : "Terminal")
    }

    private func replace(_ old: NSView, with replacement: NSView) {
        replacement.frame = old.frame
        replacement.autoresizingMask = old.autoresizingMask
        if let branch = old.superview as? TerminalDivider,
           let index = branch.arrangedSubviews.firstIndex(where: { $0 === old }) {
            old.removeFromSuperview()
            branch.insertArrangedSubview(replacement, at: index)
            branch.adjustSubviews()
        } else {
            replaceSubview(old, with: replacement)
        }
    }

    private func firstSlot(in view: NSView) -> TerminalSlot? {
        if let slot = view as? TerminalSlot { return slot }
        guard let child = (view as? TerminalDivider)?.arrangedSubviews.first else { return nil }
        return firstSlot(in: child)
    }
}

private final class TerminalSlot: NSView {
    let id: UUID
    let number: Int
    var terminal: TerminalView

    init(id: UUID, number: Int, terminal: TerminalView) {
        self.id = id
        self.number = number
        self.terminal = terminal
        super.init(frame: .zero)
        wantsLayer = true
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.spark)
    }

    required init?(coder: NSCoder) { nil }

    func highlight(_ active: Bool) {
        layer?.borderWidth = active ? 1 : 0
    }
}

private final class TerminalDivider: NSSplitView, NSSplitViewDelegate {
    init(frame: NSRect, direction: TerminalSplitDirection) {
        super.init(frame: frame)
        isVertical = direction == .right
        dividerStyle = .thin
        arrangesAllSubviews = false
        delegate = self
    }

    required init?(coder: NSCoder) { nil }

    var extent: CGFloat { isVertical ? bounds.width : bounds.height }
    override var dividerColor: NSColor { WorkspaceTheme.border }
    override var dividerThickness: CGFloat { 4 }

    private var minimumPaneSize: CGFloat { min(isVertical ? 80 : 48, max(0, extent - dividerThickness) / 4) }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        proposedMinimumPosition + minimumPaneSize
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        proposedMaximumPosition - minimumPaneSize
    }
}

extension TerminalSplitView: DockFocusablePane {
    public func focus() {
        focus(nil)
    }
}
