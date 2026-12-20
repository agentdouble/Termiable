import AppKit
import AppUI

final class InterfaceAppearanceController {
    private let observation: NSKeyValueObservation

    init(settings: TermiaSettings) {
        NSApp.appearance = settings.interfaceAppearance.overrideScheme?.nativeAppearance
        observation = NSApp.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak settings] app, _ in
            settings?.terminalAppearance.setInterfaceAppearance(InterfaceColorScheme(appearance: app.effectiveAppearance))
            WorkspaceTheme.refresh()
        }
        settings.onInterfaceAppearanceChanged = { NSApp.appearance = $0.overrideScheme?.nativeAppearance }
    }
}
