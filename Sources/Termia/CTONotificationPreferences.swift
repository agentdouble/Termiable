import Foundation

/// User preferences for CTO macOS notifications, persisted in `UserDefaults`.
struct CTONotificationPreferences: Equatable, Sendable {
    var isEnabled = false
    var notifyOnCTOMessage = true
    var notifyOnWorkerSuccess = true
    var notifyOnWorkerError = true
    var playSound = true
    var onlyWhenInBackground = true

    private static let enabledKey = "ctoNotificationsEnabled"
    private static let messageKey = "ctoNotificationsMessage"
    private static let workerSuccessKey = "ctoNotificationsWorkerSuccess"
    private static let workerErrorKey = "ctoNotificationsWorkerError"
    private static let soundKey = "ctoNotificationsSound"
    private static let onlyInBackgroundKey = "ctoNotificationsOnlyInBackground"

    init() {}

    init(
        isEnabled: Bool = false,
        notifyOnCTOMessage: Bool = true,
        notifyOnWorkerSuccess: Bool = true,
        notifyOnWorkerError: Bool = true,
        playSound: Bool = true,
        onlyWhenInBackground: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.notifyOnCTOMessage = notifyOnCTOMessage
        self.notifyOnWorkerSuccess = notifyOnWorkerSuccess
        self.notifyOnWorkerError = notifyOnWorkerError
        self.playSound = playSound
        self.onlyWhenInBackground = onlyWhenInBackground
    }

    init(defaults: UserDefaults) {
        func flag(_ key: String, _ fallback: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? fallback
        }
        isEnabled = flag(Self.enabledKey, false)
        notifyOnCTOMessage = flag(Self.messageKey, true)
        notifyOnWorkerSuccess = flag(Self.workerSuccessKey, true)
        notifyOnWorkerError = flag(Self.workerErrorKey, true)
        playSound = flag(Self.soundKey, true)
        onlyWhenInBackground = flag(Self.onlyInBackgroundKey, true)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(isEnabled, forKey: Self.enabledKey)
        defaults.set(notifyOnCTOMessage, forKey: Self.messageKey)
        defaults.set(notifyOnWorkerSuccess, forKey: Self.workerSuccessKey)
        defaults.set(notifyOnWorkerError, forKey: Self.workerErrorKey)
        defaults.set(playSound, forKey: Self.soundKey)
        defaults.set(onlyWhenInBackground, forKey: Self.onlyInBackgroundKey)
    }
}
