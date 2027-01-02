import AppKit

// MARK: - CTO Context Gauge

extension ChatableView {
    func configureContextGauge() {
        contextGauge.setAccessibilityIdentifier("chatable.cto.contextGauge")
        contextGauge.onPress = { [weak self] in
            guard let self else { return }
            makeContextMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: contextGauge)
        }
    }

    func refreshContextGauge() {
        guard state.mode == .cto else { return }
        contextGauge.show(CTOContextGauge(
            evaluation: ctoCompactionEvaluation(),
            configuredThreshold: state.autoCompactThresholdTokens
        ))
    }

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for line in contextGauge.gauge?.details ?? [] {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let compact = NSMenuItem(title: "Compacter maintenant", action: #selector(compactFromContextMenu), keyEquivalent: "")
        compact.target = self
        compact.isEnabled = !isCompactingContext
            && (state.conversationID(for: state.agent) != nil || contextGauge.gauge?.tokens != nil)
        menu.addItem(compact)
        return menu
    }

    @objc private func compactFromContextMenu() {
        compactCTOContext()
    }
}
