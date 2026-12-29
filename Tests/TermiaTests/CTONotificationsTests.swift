import AgentsCore
import AppKit
import ChatableModule
import UserNotifications
import XCTest
@testable import Termia

private final class MockNotificationCenterClient: CTONotificationCenterClient {
    var status: CTONotificationAuthorizationStatus = .authorized
    var requestGrantResult = true
    var requestAuthorizationCalls = 0
    var delivered: [CTONotificationPayload] = []
    weak var delegate: UNUserNotificationCenterDelegate?

    func setDelegate(_ delegate: UNUserNotificationCenterDelegate?) {
        self.delegate = delegate
    }

    func authorizationStatus(completion: @escaping @Sendable (CTONotificationAuthorizationStatus) -> Void) {
        completion(status)
    }

    func requestAuthorization(completion: @escaping @Sendable (Bool, Error?) -> Void) {
        requestAuthorizationCalls += 1
        status = requestGrantResult ? .authorized : .denied
        completion(requestGrantResult, nil)
    }

    func add(_ payload: CTONotificationPayload, completion: (@Sendable (Error?) -> Void)?) {
        delivered.append(payload)
        completion?(nil)
    }
}

final class CTONotificationsTests: XCTestCase {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "Termish.CTONotificationsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    private func makeWorker(
        name: String = "Audit API",
        agent: SessionAgent = .claude,
        status: CTOWorkerStatus = .done,
        summary: String = "",
        error: String? = nil,
        turnID: UUID = UUID()
    ) -> CTOWorkerRecord {
        let turn = CTOWorkerTurn(
            id: turnID,
            prompt: "Vérifie les endpoints",
            response: summary,
            error: error,
            startedAt: Date(timeIntervalSince1970: 1_000),
            finishedAt: Date(timeIntervalSince1970: 1_060)
        )
        return CTOWorkerRecord(
            name: name,
            agent: agent,
            relativePath: "app",
            directory: "/tmp/app",
            status: status,
            lastSummary: summary,
            lastError: error,
            turns: [turn],
            updatedAt: Date(timeIntervalSince1970: 1_060)
        )
    }

    // MARK: - Preferences & Persistence

    func testPreferencesDefaultsAndUserDefaultsPersistence() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = CTONotificationPreferences(defaults: defaults)
        XCTAssertFalse(initial.isEnabled)
        XCTAssertTrue(initial.notifyOnCTOMessage)
        XCTAssertTrue(initial.notifyOnWorkerSuccess)
        XCTAssertTrue(initial.notifyOnWorkerError)
        XCTAssertTrue(initial.playSound)
        XCTAssertTrue(initial.onlyWhenInBackground)

        let settings = TermiaSettings(defaults: defaults)
        var changes: [CTONotificationPreferences] = []
        settings.onCTONotificationPreferencesChanged = { changes.append($0) }

        var updated = initial
        updated.isEnabled = true
        updated.notifyOnWorkerSuccess = false
        updated.playSound = false
        updated.onlyWhenInBackground = false
        settings.ctoNotificationPreferences = updated
        // Setting an identical value should not trigger another change callback.
        settings.ctoNotificationPreferences = updated

        XCTAssertEqual(changes.count, 1)
        let reloaded = TermiaSettings(defaults: defaults).ctoNotificationPreferences
        XCTAssertEqual(reloaded, updated)
        XCTAssertTrue(reloaded.isEnabled)
        XCTAssertFalse(reloaded.notifyOnWorkerSuccess)
        XCTAssertFalse(reloaded.playSound)
        XCTAssertFalse(reloaded.onlyWhenInBackground)
    }

    // MARK: - Content Construction & Markdown Stripping

    func testMarkdownExcerptStrippingAndTruncation() {
        let raw = """
        ## Résumé de la migration

        ```cto-action
        {"action": "spawn_worker", "name": "test"}
        ```

        - **Succès** sur `my_snake_case_file.swift` avec _emphase_ et ~~ancien~~
        - Voir [le rapport complet](https://example.com/report)

        ```swift
        let ignored = true
        ```
        """
        let cleaned = CTONotificationContentBuilder.cleanExcerpt(from: raw)
        XCTAssertFalse(cleaned.contains("##"))
        XCTAssertFalse(cleaned.contains("**"))
        XCTAssertFalse(cleaned.contains("```"))
        XCTAssertFalse(cleaned.contains("spawn_worker"))
        XCTAssertFalse(cleaned.contains("https://example.com"))
        XCTAssertTrue(cleaned.contains("Résumé de la migration"))
        XCTAssertTrue(cleaned.contains("Succès sur my_snake_case_file.swift avec emphase et ancien"))
        XCTAssertTrue(cleaned.contains("Voir le rapport complet"))

        // Action-only messages produce no notification payload.
        let actionOnly = "```cto-action\n{\"action\":\"noop\"}\n```"
        XCTAssertNil(CTONotificationContentBuilder.buildCTOMessagePayload(
            tabID: UUID(),
            tabTitle: "CTO",
            messageID: UUID(),
            markdownText: actionOnly,
            playSound: true
        ))

        // Long text truncates cleanly with ellipsis at word boundary.
        let longText = Array(repeating: "correction", count: 30).joined(separator: " ")
        let truncated = CTONotificationContentBuilder.cleanExcerpt(from: longText, maxLength: 60)
        XCTAssertLessThanOrEqual(truncated.count, 60)
        XCTAssertTrue(truncated.hasSuffix("…"))
    }

    func testWorkerNotificationPayloadsForSuccessErrorAndIgnoredStatuses() {
        let tabID = UUID()
        let doneWorker = makeWorker(
            name: "Refonte UI",
            agent: .codex,
            status: .done,
            summary: "**3 fichiers** modifiés dans `SettingsController.swift`."
        )
        let donePayload = CTONotificationContentBuilder.buildWorkerFinishedPayload(
            tabID: tabID,
            worker: doneWorker,
            playSound: true
        )
        XCTAssertEqual(donePayload?.title, "Refonte UI")
        XCTAssertEqual(donePayload?.subtitle, "Codex · Terminé")
        XCTAssertEqual(donePayload?.body, "3 fichiers modifiés dans SettingsController.swift.")
        XCTAssertEqual(donePayload?.playSound, true)
        XCTAssertEqual(donePayload?.tabID, tabID)
        XCTAssertEqual(donePayload?.workerID, doneWorker.id)

        let errorWorker = makeWorker(
            name: "Build iOS",
            agent: .claude,
            status: .error,
            error: nil
        )
        let errorPayload = CTONotificationContentBuilder.buildWorkerFinishedPayload(
            tabID: tabID,
            worker: errorWorker,
            playSound: false
        )
        XCTAssertEqual(errorPayload?.title, "Build iOS")
        XCTAssertEqual(errorPayload?.subtitle, "Claude · Erreur")
        XCTAssertEqual(errorPayload?.body, "L’agent s’est arrêté avec une erreur.")
        XCTAssertEqual(errorPayload?.playSound, false)

        let cancelledWorker = makeWorker(status: .cancelled)
        XCTAssertNil(CTONotificationContentBuilder.buildWorkerFinishedPayload(
            tabID: tabID,
            worker: cancelledWorker,
            playSound: true
        ))
    }

    // MARK: - Filtering & Deduplication

    func testFilteringForegroundBackgroundAndToggles() {
        let client = MockNotificationCenterClient()
        var prefs = CTONotificationPreferences(
            isEnabled: false,
            notifyOnCTOMessage: true,
            notifyOnWorkerSuccess: true,
            notifyOnWorkerError: true,
            playSound: true,
            onlyWhenInBackground: true
        )
        var isAppActive = false
        let now = Date(timeIntervalSince1970: 10_000)

        let manager = CTONotificationManager(
            preferencesProvider: { prefs },
            client: client,
            isAppActiveProvider: { isAppActive },
            nowProvider: { now }
        )

        let tabID = UUID()

        // 1. Global disabled blocks everything.
        XCTAssertFalse(manager.notifyCTOMessage(tabID: tabID, messageID: UUID(), markdownText: "Prêt."))
        XCTAssertFalse(manager.notifyWorkerFinished(tabID: tabID, worker: makeWorker(status: .done)))
        XCTAssertTrue(client.delivered.isEmpty)

        // 2. Enabled, onlyWhenInBackground = true, app active -> blocked.
        prefs.isEnabled = true
        isAppActive = true
        XCTAssertFalse(manager.notifyCTOMessage(tabID: tabID, messageID: UUID(), markdownText: "Prêt."))
        XCTAssertFalse(manager.notifyWorkerFinished(tabID: tabID, worker: makeWorker(status: .done)))

        // 3. Enabled, onlyWhenInBackground = false, app active -> allowed.
        prefs.onlyWhenInBackground = false
        XCTAssertTrue(manager.notifyCTOMessage(tabID: tabID, messageID: UUID(), markdownText: "Prêt."))
        XCTAssertEqual(client.delivered.count, 1)

        // 4. Individual toggles respected.
        prefs.onlyWhenInBackground = true
        isAppActive = false

        prefs.notifyOnCTOMessage = false
        XCTAssertFalse(manager.notifyCTOMessage(tabID: tabID, messageID: UUID(), markdownText: "Ignoré."))

        prefs.notifyOnWorkerSuccess = false
        XCTAssertFalse(manager.notifyWorkerFinished(tabID: tabID, worker: makeWorker(status: .done, summary: "OK")))
        XCTAssertTrue(manager.notifyWorkerFinished(tabID: tabID, worker: makeWorker(status: .error, error: "Boom")))

        prefs.notifyOnWorkerError = false
        XCTAssertFalse(manager.notifyWorkerFinished(tabID: tabID, worker: makeWorker(status: .error, error: "Boom 2")))
        XCTAssertEqual(client.delivered.count, 2)
    }

    func testDeduplicationByIdentifierAndRapidContentFingerprint() {
        let client = MockNotificationCenterClient()
        let prefs = CTONotificationPreferences(isEnabled: true, onlyWhenInBackground: false)
        var now = Date(timeIntervalSince1970: 20_000)

        let manager = CTONotificationManager(
            preferencesProvider: { prefs },
            client: client,
            isAppActiveProvider: { false },
            nowProvider: { now },
            dedupeWindow: 60,
            contentDedupeWindow: 3
        )

        let tabID = UUID()
        let messageID = UUID()

        // Same messageID within 60s -> deduplicated.
        XCTAssertTrue(manager.notifyCTOMessage(tabID: tabID, messageID: messageID, markdownText: "Terminé."))
        XCTAssertFalse(manager.notifyCTOMessage(tabID: tabID, messageID: messageID, markdownText: "Terminé."))

        // Different messageID with identical body within 3s -> deduplicated.
        now = now.addingTimeInterval(1)
        XCTAssertFalse(manager.notifyCTOMessage(tabID: tabID, messageID: UUID(), markdownText: "Terminé."))

        // Different messageID with identical body after 4s -> allowed.
        now = now.addingTimeInterval(4)
        XCTAssertTrue(manager.notifyCTOMessage(tabID: tabID, messageID: UUID(), markdownText: "Terminé."))

        // Same worker turn repeated -> deduplicated, then allowed after 60s window.
        let worker = makeWorker(name: "Tests", status: .done, summary: "Vert")
        XCTAssertTrue(manager.notifyWorkerFinished(tabID: tabID, worker: worker))
        XCTAssertFalse(manager.notifyWorkerFinished(tabID: tabID, worker: worker))
        now = now.addingTimeInterval(61)
        XCTAssertTrue(manager.notifyWorkerFinished(tabID: tabID, worker: worker))

        XCTAssertEqual(client.delivered.count, 4)
    }

    // MARK: - Click Routing & Workspace Integration

    func testHandleNotificationUserInfoRoutesToTabAndWorker() {
        let client = MockNotificationCenterClient()
        let manager = CTONotificationManager(
            preferencesProvider: { CTONotificationPreferences(isEnabled: true) },
            client: client
        )

        let tabID = UUID()
        let workerID = UUID()
        var opened: [(UUID, UUID?)] = []
        manager.onOpenNotificationTarget = { t, w in opened.append((t, w)) }

        XCTAssertFalse(manager.handleNotificationUserInfo([:]))
        XCTAssertTrue(manager.handleNotificationUserInfo([
            CTONotificationPayload.tabIDUserInfoKey: tabID.uuidString,
        ]))
        XCTAssertTrue(manager.handleNotificationUserInfo([
            CTONotificationPayload.tabIDUserInfoKey: tabID.uuidString,
            CTONotificationPayload.workerIDUserInfoKey: workerID.uuidString,
        ]))

        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(opened[0].0, tabID)
        XCTAssertNil(opened[0].1)
        XCTAssertEqual(opened[1].0, tabID)
        XCTAssertEqual(opened[1].1, workerID)
    }

    func testNotificationClickOpensCTOViewInWorkspace() throws {
        _ = NSApplication.shared
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("termia-notif-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = TermiaSettings(defaults: defaults)
        let client = MockNotificationCenterClient()
        let manager = CTONotificationManager(
            preferencesProvider: { settings.ctoNotificationPreferences },
            client: client
        )
        let store = WorkspaceStore(url: tempDir.appendingPathComponent("workspace.json"))
        let workspace = WorkspaceController(settings: settings, store: store, ctoNotifications: manager)
        _ = workspace.view
        let ctoChat = workspace.ctoChatView()
        workspace.showSettings()
        XCTAssertFalse(workspace.isShowingCTO)

        let handled = manager.handleNotificationUserInfo([
            CTONotificationPayload.tabIDUserInfoKey: ctoChat.state.id.uuidString,
        ])
        XCTAssertTrue(handled)
        XCTAssertTrue(workspace.isShowingCTO)
    }

    // MARK: - Settings UI & Search

    func testSettingsSearchFindsNotificationEntries() {
        let notifMatches = SettingsSearchEntry.matching("notifications")
        XCTAssertFalse(notifMatches.isEmpty)
        XCTAssertTrue(notifMatches.allSatisfy { $0.pane == .notifications })

        let bgMatches = SettingsSearchEntry.matching("arriere-plan")
        XCTAssertEqual(bgMatches.map(\.pane), [.notifications])
    }

    func testNotificationSettingsViewAuthorizationAndToggleBehavior() throws {
        _ = NSApplication.shared
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        let client = MockNotificationCenterClient()
        client.status = .notDetermined
        client.requestGrantResult = false
        let manager = CTONotificationManager(
            preferencesProvider: { settings.ctoNotificationPreferences },
            client: client
        )

        let view = NotificationSettingsView(settings: settings, notifications: manager)
        var openedSystemSettings = false
        view.openSystemNotificationSettings = { openedSystemSettings = true }

        // Initially disabled -> detail switches disabled, denied row hidden.
        XCTAssertEqual(view.globalToggle.state, .off)
        XCTAssertTrue(view.detailToggles.allSatisfy { !$0.control.isEnabled })
        XCTAssertTrue(view.deniedRow.isHidden)

        // Enabling triggers system authorization request; denial shows the denied row.
        view.globalToggle.state = .on
        view.globalToggle.sendAction(view.globalToggle.action, to: view.globalToggle.target)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(client.requestAuthorizationCalls, 1)
        XCTAssertTrue(settings.ctoNotificationPreferences.isEnabled)
        XCTAssertTrue(view.detailToggles.allSatisfy { $0.control.isEnabled })
        XCTAssertFalse(view.deniedRow.isHidden)

        // Clicking "Ouvrir Réglages…" invokes the system settings opener.
        view.openSettingsButton.sendAction(view.openSettingsButton.action, to: view.openSettingsButton.target)
        XCTAssertTrue(openedSystemSettings)

        // When user grants permission later and returns, denied row hides.
        client.status = .authorized
        view.refreshAuthorizationStatus()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(view.deniedRow.isHidden)
    }

    // MARK: - Visual Snapshots (Jour / Nuit)

    /// Captures Light (Jour) and Dark (Nuit) screenshots of the Notification Settings screen when `CTO_NOTIFICATION_SNAPSHOT_DIR` is set.
    func testRenderNotificationSettingsSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_NOTIFICATION_SNAPSHOT_DIR"] else {
            throw XCTSkip("CTO_NOTIFICATION_SNAPSHOT_DIR absent.")
        }
        _ = NSApplication.shared
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        settings.ctoNotificationPreferences = CTONotificationPreferences(
            isEnabled: true,
            notifyOnCTOMessage: true,
            notifyOnWorkerSuccess: true,
            notifyOnWorkerError: true,
            playSound: true,
            onlyWhenInBackground: true
        )

        func capture(_ fileName: String, appearance: NSAppearance.Name, status: CTONotificationAuthorizationStatus) throws {
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            let client = MockNotificationCenterClient()
            client.status = status
            let manager = CTONotificationManager(
                preferencesProvider: { settings.ctoNotificationPreferences },
                client: client
            )
            let controller = SettingsController(settings: settings, notifications: manager)
            controller.select(.notifications)
            controller.notificationSettings.applyAuthorizationStatus(status)

            let size = NSSize(width: 720, height: 560)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentViewController = controller
            window.setContentSize(size)
            controller.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))

            let rep = try XCTUnwrap(controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds))
            controller.view.cacheDisplay(in: controller.view.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let url = URL(fileURLWithPath: directory).appendingPathComponent(fileName)
            try data.write(to: url)
            window.contentViewController = nil
        }

        try capture("notifications-jour.png", appearance: .aqua, status: .authorized)
        try capture("notifications-nuit.png", appearance: .darkAqua, status: .authorized)
        try capture("notifications-refuse-nuit.png", appearance: .darkAqua, status: .denied)
    }
}
