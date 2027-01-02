import AppKit
import AppUI

/// Shared look of the CTO settings sections.
enum CTOSettingsRow {
    static let spacing: CGFloat = 10

    static func title(_ text: String) -> NSTextField {
        WorkspaceTheme.label(text, size: 13, color: WorkspaceTheme.text, weight: .semibold)
    }

    static func make(_ title: String, _ control: NSView) -> NSView {
        let label = WorkspaceTheme.label(title, size: 12, color: WorkspaceTheme.muted, weight: .regular)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return line([label, NSView(), control])
    }

    static func line(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }
}

/// Every technical setting of a CTO tab in one place: orchestrator, workers, Kanban, then screen access.
final class CTOSettingsPopoverController: NSViewController {
    static let width: CGFloat = 340

    let workers: CTOWorkerSettingsController
    /// `nil` over SSH, where Factory Studio is out of reach.
    let kanban: CTOKanbanSettingsController?
    /// `nil` over SSH, where this Mac's screen is out of reach.
    let screen: CTOScreenAccessController?
    let voiceSection: NSView?

    private let agentSelector: NSPopUpButton
    private let modelSelector: NSPopUpButton
    private let effortSelector: NSPopUpButton
    private let autoCompactSelector: NSPopUpButton?
    private let usageLabel: NSTextField
    private lazy var modelRow = CTOSettingsRow.make("Modèle", modelSelector)
    private let stack = NSStackView()

    /// The selectors belong to the chat view, which keeps them in sync whether the popover is open or not.
    init(
        agentSelector: NSPopUpButton,
        modelSelector: NSPopUpButton,
        effortSelector: NSPopUpButton,
        autoCompactSelector: NSPopUpButton? = nil,
        usageLabel: NSTextField,
        workers: CTOWorkerSettingsController,
        kanban: CTOKanbanSettingsController? = nil,
        screen: CTOScreenAccessController?,
        voiceSection: NSView? = nil
    ) {
        self.agentSelector = agentSelector
        self.modelSelector = modelSelector
        self.effortSelector = effortSelector
        self.autoCompactSelector = autoCompactSelector
        self.usageLabel = usageLabel
        self.workers = workers
        self.kanban = kanban
        self.screen = screen
        self.voiceSection = voiceSection
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        WorkspaceTheme.fill(root, color: WorkspaceTheme.canvas)
        view = root

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = CTOSettingsRow.spacing
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        add(CTOSettingsRow.line([CTOSettingsRow.title("Orchestrateur"), NSView(), usageLabel]))
        add(CTOSettingsRow.make("Agent", agentSelector))
        add(modelRow)
        add(CTOSettingsRow.make("Effort", effortSelector))
        if let autoCompactSelector {
            add(CTOSettingsRow.make("Compaction auto", autoCompactSelector))
        }

        workers.onLayoutChange = { [weak self] in self?.fitContent() }
        kanban?.onLayoutChange = { [weak self] in self?.fitContent() }
        screen?.onLayoutChange = { [weak self] in self?.fitContent() }
        for section in [workers, kanban, screen].compactMap({ $0 as NSViewController? }) {
            addDivider()
            addChild(section)
            add(section.view)
        }
        if let voiceSection {
            addDivider()
            add(voiceSection)
        }

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        refresh()
    }

    /// Follows the chat view after an agent, model list or usage change.
    func refresh() {
        guard isViewLoaded else { return }
        modelRow.isHidden = modelSelector.isHidden
        fitContent()
    }

    private func fitContent() {
        guard isViewLoaded else { return }
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    private func add(_ section: NSView) {
        stack.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func addDivider() {
        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(14, after: last) }
        add(divider)
        stack.setCustomSpacing(14, after: divider)
    }
}
