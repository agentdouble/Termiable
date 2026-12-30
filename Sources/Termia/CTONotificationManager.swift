import AppKit
import AppUI
import ChatableModule
import Foundation
import UserNotifications

enum CTONotificationAuthorizationStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case unavailable
}

struct CTONotificationPayload: Equatable, Sendable {
    let identifier: String
    let dedupeKey: String
    let title: String
    let subtitle: String?
    let body: String
    let playSound: Bool
    let tabID: UUID
    let workerID: UUID?

    static let tabIDUserInfoKey = "ctoTabID"
    static let workerIDUserInfoKey = "ctoWorkerID"

    var userInfo: [String: String] {
        var info = [Self.tabIDUserInfoKey: tabID.uuidString]
        if let workerID {
            info[Self.workerIDUserInfoKey] = workerID.uuidString
        }
        return info
    }
}

protocol CTONotificationCenterClient: AnyObject {
    func setDelegate(_ delegate: UNUserNotificationCenterDelegate?)
    func authorizationStatus(completion: @escaping @Sendable (CTONotificationAuthorizationStatus) -> Void)
    func requestAuthorization(completion: @escaping @Sendable (Bool, Error?) -> Void)
    func add(_ payload: CTONotificationPayload, completion: (@Sendable (Error?) -> Void)?)
}

/// Safe wrapper around `UNUserNotificationCenter.current()` that avoids crashing in unbundled binaries (e.g. `swift test`).
final class SystemNotificationCenterClient: CTONotificationCenterClient {
    static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private var center: UNUserNotificationCenter? {
        Self.isBundledApp ? UNUserNotificationCenter.current() : nil
    }

    func setDelegate(_ delegate: UNUserNotificationCenterDelegate?) {
        center?.delegate = delegate
    }

    func authorizationStatus(completion: @escaping @Sendable (CTONotificationAuthorizationStatus) -> Void) {
        guard let center else {
            completion(.unavailable)
            return
        }
        center.getNotificationSettings { settings in
            let mapped: CTONotificationAuthorizationStatus
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                mapped = .authorized
            case .denied:
                mapped = .denied
            case .notDetermined:
                mapped = .notDetermined
            @unknown default:
                mapped = .notDetermined
            }
            completion(mapped)
        }
    }

    func requestAuthorization(completion: @escaping @Sendable (Bool, Error?) -> Void) {
        guard let center else {
            completion(false, nil)
            return
        }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            completion(granted, error)
        }
    }

    func add(_ payload: CTONotificationPayload, completion: (@Sendable (Error?) -> Void)? = nil) {
        guard let center else {
            completion?(nil)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = payload.title
        if let subtitle = payload.subtitle, !subtitle.isEmpty {
            content.subtitle = subtitle
        }
        content.body = payload.body
        content.sound = payload.playSound ? .default : nil
        content.userInfo = payload.userInfo
        let request = UNNotificationRequest(identifier: payload.identifier, content: content, trigger: nil)
        center.add(request) { error in
            completion?(error)
        }
    }
}

/// Converts raw Markdown CTO responses and worker outputs into clean, concise notification excerpts.
enum CTONotificationContentBuilder {
    static let defaultMaxBodyLength = 180

    static func cleanExcerpt(from markdown: String, maxLength: Int = defaultMaxBodyLength) -> String {
        var text = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // 1. Always strip internal Goal markers and ```cto-action ... ``` blocks completely.
        text = KanbanMarkdownRenderer.strippingInternalGoalComments(from: text)
        text = replacingRegex(text, pattern: #"```cto-action[\s\S]*?```"#, with: " ")

        // 2. Replace fenced code blocks with a space if prose exists outside; otherwise keep their inner text.
        let withoutFences = replacingRegex(text, pattern: #"```[\s\S]*?```"#, with: " ")
        if withoutFences.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = replacingRegex(text, pattern: #"(?m)^```[^\n]*$"#, with: "")
        } else {
            text = withoutFences
        }

        // 2b. Strip HTML comments and HTML/XML tags.
        text = replacingRegex(text, pattern: #"<!--[\s\S]*?(?:-->|$)"#, with: " ")
        text = replacingRegex(text, pattern: #"(?i)</?(?:br|p|div|li|tr|td|th|h[1-6])\b[^<>]*>"#, with: " ")
        text = replacingRegex(text, pattern: #"</?[A-Za-z][A-Za-z0-9:_-]*(?:\s[^<>]*)?>"#, with: "")

        // 3. Replace Markdown images ![alt](url) -> alt, and links [label](url) -> label.
        text = replacingRegex(text, pattern: #"!\[([^\]]*)\]\([^\)]+\)"#, with: "$1")
        text = replacingRegex(text, pattern: #"\[([^\]]+)\]\([^\)]+\)"#, with: "$1")

        // 4. Strip inline code backticks while keeping their content.
        text = text.replacingOccurrences(of: "`", with: "")

        // 5. Strip Markdown headings, blockquotes, list bullets/numbers, horizontal rules.
        text = replacingRegex(text, pattern: #"(?m)^\s{0,3}(?:#{1,6}\s+|>\s*|[-*+•]\s+|\d+[.)]\s+|(?:[-*_]\s*){3,}$)"#, with: "")

        // 6. Strip bold, italic, and strikethrough markers without damaging snake_case identifiers.
        text = replacingRegex(text, pattern: #"\*\*(.+?)\*\*"#, with: "$1")
        text = replacingRegex(text, pattern: #"__(.+?)__"#, with: "$1")
        text = replacingRegex(text, pattern: #"~~(.+?)~~"#, with: "$1")
        text = replacingRegex(text, pattern: #"(?<!\*)\*(?!\s)(.+?)(?<!\s)\*(?!\*)"#, with: "$1")
        text = replacingRegex(text, pattern: #"(?<![A-Za-z0-9_])_(?!\s)(.+?)(?<!\s)_(?![A-Za-z0-9_])"#, with: "$1")

        // 7. Collapse whitespace and newlines into clean single spaces.
        text = replacingRegex(text, pattern: #"\s+"#, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !text.isEmpty else { return "" }
        return truncate(text, maxLength: maxLength)
    }

    static func truncate(_ text: String, maxLength: Int) -> String {
        guard maxLength > 1, text.count > maxLength else { return text }
        let limit = maxLength - 1
        let prefix = String(text.prefix(limit))
        if let lastSpace = prefix.lastIndex(of: " "),
           prefix.distance(from: prefix.startIndex, to: lastSpace) >= max(16, limit / 2) {
            return String(prefix[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    static func buildCTOMessagePayload(
        tabID: UUID,
        tabTitle: String?,
        messageID: UUID,
        markdownText: String,
        playSound: Bool
    ) -> CTONotificationPayload? {
        let excerpt = cleanExcerpt(from: markdownText)
        guard !excerpt.isEmpty else { return nil }
        let cleanedTabTitle = tabTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title: String
        if cleanedTabTitle.isEmpty || cleanedTabTitle == "CTO" {
            title = "CTO"
        } else if cleanedTabTitle.hasPrefix("CTO") {
            title = cleanedTabTitle
        } else {
            title = "CTO · \(cleanedTabTitle)"
        }
        let dedupeKey = "cto-message:\(tabID.uuidString):\(messageID.uuidString)"
        return CTONotificationPayload(
            identifier: dedupeKey,
            dedupeKey: dedupeKey,
            title: title,
            subtitle: nil,
            body: excerpt,
            playSound: playSound,
            tabID: tabID,
            workerID: nil
        )
    }

    static func buildWorkerFinishedPayload(
        tabID: UUID,
        worker: CTOWorkerRecord,
        playSound: Bool
    ) -> CTONotificationPayload? {
        guard worker.status == .done || worker.status == .error else { return nil }
        let isError = worker.status == .error
        let subtitle = isError ? "\(worker.agent.title) · Erreur" : "\(worker.agent.title) · Terminé"
        let rawBody: String
        if isError {
            rawBody = worker.lastError ?? worker.turns.last?.error ?? ""
        } else {
            rawBody = worker.lastSummary.isEmpty ? (worker.turns.last?.response ?? "") : worker.lastSummary
        }
        let cleanedBody = cleanExcerpt(from: rawBody)
        let body = cleanedBody.isEmpty
            ? (isError ? "L’agent s’est arrêté avec une erreur." : "Tâche terminée.")
            : cleanedBody
        let turnToken = worker.turns.last?.id.uuidString ?? String(Int(worker.updatedAt.timeIntervalSince1970))
        let dedupeKey = "cto-worker:\(tabID.uuidString):\(worker.id.uuidString):\(turnToken):\(worker.status.rawValue)"
        return CTONotificationPayload(
            identifier: dedupeKey,
            dedupeKey: dedupeKey,
            title: worker.name,
            subtitle: subtitle,
            body: body,
            playSound: playSound,
            tabID: tabID,
            workerID: worker.id
        )
    }

    private static func replacingRegex(_ input: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return input }
        return regex.stringByReplacingMatches(
            in: input,
            options: [],
            range: NSRange(location: 0, length: (input as NSString).length),
            withTemplate: template
        )
    }
}

/// Coordinates macOS user notifications for CTO messages and worker completions, with filtering and deduplication.
final class CTONotificationManager: NSObject, UNUserNotificationCenterDelegate {
    private let preferencesProvider: () -> CTONotificationPreferences
    private let client: CTONotificationCenterClient
    private let isAppActiveProvider: () -> Bool
    private let nowProvider: () -> Date
    private let dedupeWindow: TimeInterval
    private let contentDedupeWindow: TimeInterval

    private var recentDedupeKeys: [String: Date] = [:]
    private var recentContentFingerprints: [String: Date] = [:]

    /// Called on the main queue when the user clicks a CTO notification.
    var onOpenNotificationTarget: ((_ tabID: UUID, _ workerID: UUID?) -> Void)?

    init(
        preferencesProvider: @escaping () -> CTONotificationPreferences,
        client: CTONotificationCenterClient = SystemNotificationCenterClient(),
        isAppActiveProvider: @escaping () -> Bool = { NSApp?.isActive ?? false },
        nowProvider: @escaping () -> Date = Date.init,
        dedupeWindow: TimeInterval = 60,
        contentDedupeWindow: TimeInterval = 3
    ) {
        self.preferencesProvider = preferencesProvider
        self.client = client
        self.isAppActiveProvider = isAppActiveProvider
        self.nowProvider = nowProvider
        self.dedupeWindow = dedupeWindow
        self.contentDedupeWindow = contentDedupeWindow
        super.init()
        self.client.setDelegate(self)
    }

    func authorizationStatus(completion: @escaping @Sendable (CTONotificationAuthorizationStatus) -> Void) {
        client.authorizationStatus(completion: completion)
    }

    func requestAuthorization(completion: @escaping @Sendable (Bool, Error?) -> Void) {
        client.requestAuthorization(completion: completion)
    }

    @discardableResult
    func notifyCTOMessage(
        tabID: UUID,
        tabTitle: String? = nil,
        messageID: UUID,
        markdownText: String
    ) -> Bool {
        let preferences = preferencesProvider()
        guard preferences.isEnabled, preferences.notifyOnCTOMessage else { return false }
        guard !preferences.onlyWhenInBackground || !isAppActiveProvider() else { return false }
        guard let payload = CTONotificationContentBuilder.buildCTOMessagePayload(
            tabID: tabID,
            tabTitle: tabTitle,
            messageID: messageID,
            markdownText: markdownText,
            playSound: preferences.playSound
        ) else {
            return false
        }
        return deliverIfNotDuplicate(payload)
    }

    @discardableResult
    func notifyWorkerFinished(tabID: UUID, worker: CTOWorkerRecord) -> Bool {
        let preferences = preferencesProvider()
        guard preferences.isEnabled else { return false }
        switch worker.status {
        case .done:
            guard preferences.notifyOnWorkerSuccess else { return false }
        case .error:
            guard preferences.notifyOnWorkerError else { return false }
        case .running, .cancelled:
            return false
        }
        guard !preferences.onlyWhenInBackground || !isAppActiveProvider() else { return false }
        guard let payload = CTONotificationContentBuilder.buildWorkerFinishedPayload(
            tabID: tabID,
            worker: worker,
            playSound: preferences.playSound
        ) else {
            return false
        }
        return deliverIfNotDuplicate(payload)
    }

    /// Parses notification `userInfo` and dispatches navigation to the matching CTO tab (and optional worker).
    @discardableResult
    func handleNotificationUserInfo(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let rawTabID = userInfo[CTONotificationPayload.tabIDUserInfoKey] as? String,
              let tabID = UUID(uuidString: rawTabID) else {
            return false
        }
        let workerID = (userInfo[CTONotificationPayload.workerIDUserInfoKey] as? String).flatMap(UUID.init(uuidString:))
        if Thread.isMainThread {
            onOpenNotificationTarget?(tabID, workerID)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.onOpenNotificationTarget?(tabID, workerID)
            }
        }
        return true
    }

    private func deliverIfNotDuplicate(_ payload: CTONotificationPayload) -> Bool {
        let now = nowProvider()
        pruneExpired(relativeTo: now)

        if let previous = recentDedupeKeys[payload.dedupeKey], now.timeIntervalSince(previous) < dedupeWindow {
            return false
        }
        let fingerprint = "\(payload.tabID.uuidString)|\(payload.workerID?.uuidString ?? "")|\(payload.title)|\(payload.subtitle ?? "")|\(payload.body)"
        if let previous = recentContentFingerprints[fingerprint], now.timeIntervalSince(previous) < contentDedupeWindow {
            return false
        }

        recentDedupeKeys[payload.dedupeKey] = now
        recentContentFingerprints[fingerprint] = now
        client.add(payload, completion: nil)
        return true
    }

    private func pruneExpired(relativeTo now: Date) {
        recentDedupeKeys = recentDedupeKeys.filter { now.timeIntervalSince($0.value) < dedupeWindow }
        recentContentFingerprints = recentContentFingerprints.filter { now.timeIntervalSince($0.value) < contentDedupeWindow }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let preferences = preferencesProvider()
        guard preferences.isEnabled, !preferences.onlyWhenInBackground else {
            completionHandler([])
            return
        }
        var options: UNNotificationPresentationOptions = [.banner, .list]
        if preferences.playSound {
            options.insert(.sound)
        }
        completionHandler(options)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        _ = handleNotificationUserInfo(response.notification.request.content.userInfo)
        completionHandler()
    }
}
