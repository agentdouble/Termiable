import AppKit

/// Tracks whether a host `NSWindow` is currently visible (attached, not miniaturized, and not occluded)
/// and notifies listeners only when effective visibility actually changes.
public final class WindowVisibilityObserver {
    private static let observedNotifications: [Notification.Name] = [
        NSWindow.didChangeOcclusionStateNotification,
        NSWindow.didMiniaturizeNotification,
        NSWindow.didDeminiaturizeNotification,
    ]

    private let notificationCenter: NotificationCenter
    private weak var observedWindow: NSWindow?
    private var tokens: [NSObjectProtocol] = []

    public private(set) var isVisible: Bool = false
    public var onVisibilityChanged: ((Bool) -> Void)?

    public init(
        notificationCenter: NotificationCenter = .default,
        onVisibilityChanged: ((Bool) -> Void)? = nil
    ) {
        self.notificationCenter = notificationCenter
        self.onVisibilityChanged = onVisibilityChanged
    }

    deinit {
        removeObservers()
    }

    public static func isWindowVisible(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    public func attach(to window: NSWindow?) {
        if let window, let observedWindow, observedWindow === window {
            updateVisibility()
            return
        }

        removeObservers()
        observedWindow = window

        if let window {
            tokens = Self.observedNotifications.map { name in
                notificationCenter.addObserver(
                    forName: name,
                    object: window,
                    queue: nil
                ) { [weak self] _ in
                    self?.updateVisibility()
                }
            }
        }

        updateVisibility()
    }

    public func detach() {
        attach(to: nil)
    }

    private func removeObservers() {
        for token in tokens {
            notificationCenter.removeObserver(token)
        }
        tokens.removeAll()
    }

    private func updateVisibility() {
        let nextVisible = Self.isWindowVisible(observedWindow)
        guard nextVisible != isVisible else { return }
        isVisible = nextVisible
        onVisibilityChanged?(nextVisible)
    }
}
