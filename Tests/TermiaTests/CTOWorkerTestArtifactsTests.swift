import AgentsCore
import AppKit
import AppUI
import XCTest
@testable import ChatableModule

private final class ArtifactsStubAgentClient: ChatableAgentRunning, @unchecked Sendable {
    final class Handle: ChatableTurnHandle, @unchecked Sendable {
        func cancel() {}
    }

    struct Turn {
        let request: ChatableTurnRequest
        let onComplete: @Sendable (ChatableTurnOutcome) -> Void
    }

    private(set) var turns: [Turn] = []

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        turns.append(Turn(request: request, onComplete: onComplete))
        return Handle()
    }
}

final class CTOWorkerTestArtifactsTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-artifacts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.resolvingSymlinksInPath()
    }

    private func writeTinyPNG(to url: URL) throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 20,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 32, height: 20)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }

    // MARK: - Link Extraction

    func testExtractsBareAndMarkdownLinksWithPunctuationCleanupAndDeduplication() {
        let output = """
        Fonctionnalité prête :
        - [Preview locale](http://localhost:3000/dashboard)
        - Voir aussi http://localhost:3000/dashboard/.
        - Commit déployé : (https://github.com/agentdouble/termia/commit/10a284a98765), et PR https://github.com/agentdouble/termia/pull/42!
        - Référence : https://en.wikipedia.org/wiki/Swift_(programming_language).
        - Doublon brut : https://github.com/agentdouble/termia/pull/42;

        ```swift
        // Ne doit pas être extrait :
        let ignored = "https://should-not-appear.example.com/code"
        ```
        """

        let artifacts = CTOWorkerArtifactsExtractor.extract(from: output)
        XCTAssertTrue(artifacts.screenshots.isEmpty)
        XCTAssertEqual(artifacts.links.count, 4)

        XCTAssertEqual(artifacts.links[0].title, "Preview locale")
        XCTAssertEqual(artifacts.links[0].target, "http://localhost:3000/dashboard")
        XCTAssertEqual(artifacts.links[0].symbolName, "play.circle")

        XCTAssertEqual(artifacts.links[1].title, "Commit 10a284a")
        XCTAssertEqual(artifacts.links[1].target, "https://github.com/agentdouble/termia/commit/10a284a98765")
        XCTAssertEqual(artifacts.links[1].symbolName, "arrow.triangle.branch")

        XCTAssertEqual(artifacts.links[2].title, "PR #42")
        XCTAssertEqual(artifacts.links[2].target, "https://github.com/agentdouble/termia/pull/42")

        XCTAssertEqual(artifacts.links[3].target, "https://en.wikipedia.org/wiki/Swift_(programming_language)")
    }

    func testExtractsExistingScreenshotsAndIgnoresMissingOnes() throws {
        let dir = try makeTempDir()
        let png = dir.appendingPathComponent("after.png")
        let jpg = dir.appendingPathComponent("detail.jpg")
        let webp = dir.appendingPathComponent("compact.webp")
        let missing = dir.appendingPathComponent("missing.png")

        try writeTinyPNG(to: png)
        try Data("jpg".utf8).write(to: jpg)
        try Data("webp".utf8).write(to: webp)

        let output = """
        Captures réalisées :
        ![Écran principal](\(png.path))
        - Doublon direct : `\(png.path)`.
        - Détail : \(jpg.absoluteString)
        - Format léger : `compact.webp`
        - Fichier inexistant : \(missing.path)
        - Autre inexistant : ![Absent](\(missing.path))
        """

        let artifacts = CTOWorkerArtifactsExtractor.extract(from: output, workingDirectory: dir.path)
        XCTAssertTrue(artifacts.links.isEmpty)
        XCTAssertEqual(artifacts.screenshots.map(\.path), [png.path, jpg.path, webp.path])
        XCTAssertEqual(artifacts.screenshots[0].title, "Écran principal")
        XCTAssertEqual(artifacts.screenshots[1].displayTitle, "detail.jpg")
        XCTAssertEqual(artifacts.screenshots[2].displayTitle, "compact.webp")
    }

    func testExtractsExistingAppBundlesAndDeliverablesWhileIgnoringSourceFiles() throws {
        let dir = try makeTempDir()
        let dist = dir.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: true)

        let appBundle = dist.appendingPathComponent("Termiable Dev.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)
        let htmlReport = dir.appendingPathComponent("preview.html")
        try "<html></html>".write(to: htmlReport, atomically: true, encoding: .utf8)
        let swiftSource = dir.appendingPathComponent("Feature.swift")
        try "struct Feature {}".write(to: swiftSource, atomically: true, encoding: .utf8)
        let missingApp = dist.appendingPathComponent("Missing.app")

        let output = """
        - App compilée : `dist/Termiable Dev.app`
        - [Aperçu HTML](\(htmlReport.path))
        - Code modifié : [Feature.swift](\(swiftSource.absoluteString)#L1-L5) et `\(swiftSource.path)`
        - Absente : `\(missingApp.path)`
        """

        let artifacts = CTOWorkerArtifactsExtractor.extract(from: output, workingDirectory: dir.path)
        XCTAssertEqual(artifacts.links.count, 2)
        XCTAssertEqual(artifacts.links[0].title, "Aperçu HTML")
        XCTAssertEqual(artifacts.links[0].target, htmlReport.path)
        XCTAssertEqual(artifacts.links[0].resolvedURL, htmlReport)
        XCTAssertEqual(artifacts.links[1].title, "Termiable Dev.app")
        XCTAssertEqual(artifacts.links[1].target, appBundle.path)
        XCTAssertEqual(artifacts.links[1].symbolName, "app.badge.checkmark")
        XCTAssertEqual(artifacts.links[1].resolvedURL, appBundle)
    }

    func testExtractsStructuredCTOArtifactsBlockAndDeduplicatesAgainstProse() throws {
        let dir = try makeTempDir()
        let shot = dir.appendingPathComponent("proof.png")
        try writeTinyPNG(to: shot)

        let output = """
        Terminé ! Teste sur http://localhost:5173.

        ```cto-artifacts
        {
          "links": [
            {"title": "Ouvrir le studio", "url": "http://localhost:5173"}
          ],
          "screenshots": [
            {"title": "Rendu final", "path": "proof.png"}
          ]
        }
        ```
        """

        let artifacts = CTOWorkerArtifactsExtractor.extract(from: output, workingDirectory: dir.path)
        XCTAssertEqual(artifacts.links.count, 1)
        XCTAssertEqual(artifacts.links[0].title, "Ouvrir le studio")
        XCTAssertEqual(artifacts.links[0].target, "http://localhost:5173")
        XCTAssertEqual(artifacts.screenshots.count, 1)
        XCTAssertEqual(artifacts.screenshots[0].path, shot.path)
        XCTAssertEqual(artifacts.screenshots[0].title, "Rendu final")
    }

    // MARK: - Codable Serialization

    func testCodableRoundTripAndLegacyDecoding() throws {
        let link = CTOWorkerLink(title: "Preview", target: "http://localhost:3000")
        let shot = CTOWorkerScreenshot(path: "/tmp/preview.png", title: "Accueil")
        let fixedDate = Date(timeIntervalSince1970: 1_767_000_000)
        let worker = CTOWorkerRecord(
            name: "web · header",
            agent: .claude,
            relativePath: "web",
            directory: "/tmp/web",
            status: .done,
            lastSummary: "Prêt sur http://localhost:3000",
            testLinks: [link],
            screenshots: [shot],
            createdAt: fixedDate,
            updatedAt: fixedDate
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let encoded = try encoder.encode(worker)
        let decoded = try decoder.decode(CTOWorkerRecord.self, from: encoded)
        XCTAssertEqual(decoded, worker)
        XCTAssertEqual(decoded.testLinks, [link])
        XCTAssertEqual(decoded.screenshots, [shot])

        // Legacy worker JSON without testLinks or screenshots must still decode cleanly
        let legacyJSON = """
        {"id":"\(UUID().uuidString)","name":"legacy","agent":"codex","relativePath":"app","directory":"/tmp/app","status":"done","lastSummary":"OK","turns":[],"createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:05:00Z"}
        """
        let legacy = try decoder.decode(CTOWorkerRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.testLinks, [])
        XCTAssertEqual(legacy.screenshots, [])
    }

    // MARK: - Worker Lifecycle & Prompts

    @MainActor
    func testWorkerManagerExtractsArtifactsAtTurnCompletionAndExposesThemInControlAndPrompts() throws {
        let root = try makeTempDir()
        let appDir = root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let shot1 = appDir.appendingPathComponent("screen1.png")
        let shot2 = appDir.appendingPathComponent("screen2.png")
        try writeTinyPNG(to: shot1)
        try writeTinyPNG(to: shot2)

        let client = ArtifactsStubAgentClient()
        let manager = CTOWorkerManager(tabID: UUID(), rootDirectory: root.path, connection: nil, agentClient: client)

        let spawned = try manager.spawnWorker(.init(name: "app · UI", path: "app", prompt: "Ajoute la carte", agent: .claude))
        client.turns[0].onComplete(.success(.init(
            conversationID: "conv-1",
            responseText: "Feature disponible sur [Preview](http://localhost:4000) avec capture `screen1.png`."
        )))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let afterFirst = try XCTUnwrap(manager.worker(id: spawned.id))
        XCTAssertEqual(afterFirst.testLinks.map(\.target), ["http://localhost:4000"])
        XCTAssertEqual(afterFirst.screenshots.map(\.path), [shot1.path])

        let control = afterFirst.toControlDictionary()
        let controlLinks = try XCTUnwrap(control["test_links"] as? [[String: Any]])
        XCTAssertEqual(controlLinks.first?["target"] as? String, "http://localhost:4000")
        let controlShots = try XCTUnwrap(control["screenshots"] as? [[String: Any]])
        XCTAssertEqual(controlShots.first?["path"] as? String, shot1.path)

        let completionPrompt = CTOPromptBuilder.workerCompletionPrompt(
            completedWorkers: [afterFirst],
            allWorkers: [afterFirst],
            tabID: manager.tabID
        )
        XCTAssertTrue(completionPrompt.contains("[Preview](http://localhost:4000)"))
        XCTAssertTrue(completionPrompt.contains(shot1.path))

        // Follow-up turn merges new artifacts while keeping earlier valid ones
        _ = try manager.sendToWorker(id: spawned.id, prompt: "Ajoute le lien PR et une seconde capture")
        client.turns[1].onComplete(.success(.init(
            conversationID: "conv-1",
            responseText: "PR créée : https://github.com/agentdouble/termia/pull/99 et capture `screen2.png`."
        )))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let afterSecond = try XCTUnwrap(manager.worker(id: spawned.id))
        XCTAssertEqual(afterSecond.testLinks.map(\.target), [
            "https://github.com/agentdouble/termia/pull/99",
            "http://localhost:4000",
        ])
        XCTAssertEqual(afterSecond.screenshots.map(\.path), [shot2.path, shot1.path])
    }

    func testCTOPromptIncludesVerificationProofRule() {
        let rule = CTOPromptBuilder.workerVerificationProofRule
        XCTAssertTrue(rule.contains("preuve cliquable"))
        XCTAssertTrue(rule.contains("capture d’écran"))

        for remote in [false, true] {
            let full = CTOPromptBuilder.systemInstructions(
                tabID: UUID(),
                rootDirectory: "/tmp",
                projects: [],
                workers: [],
                isRemoteSSH: remote
            )
            XCTAssertTrue(full.contains("11. \(rule)"))

            let wrapped = CTOPromptBuilder.wrapUserPrompt(
                "Ajoute un bouton",
                tabID: UUID(),
                rootDirectory: "/tmp",
                projects: [],
                workers: [],
                isRemoteSSH: remote,
                includeFullSystemInstructions: false
            )
            XCTAssertTrue(wrapped.contains(rule))
        }
    }

    // MARK: - UI Card & Inspector

    @MainActor
    func testWorkerCardAndInspectorRenderClickableLinksAndScreenshots() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        let shot = dir.appendingPathComponent("result.png")
        try writeTinyPNG(to: shot)
        let appBundle = dir.appendingPathComponent("Demo.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)

        let worker = CTOWorkerRecord(
            name: "demo · preview",
            agent: .claude,
            relativePath: "demo",
            directory: dir.path,
            status: .done,
            lastSummary: "Prêt à tester sur [Preview](http://localhost:3000).",
            turns: [CTOWorkerTurn(prompt: "Crée la vue", response: "Voir [Preview](http://localhost:3000)")],
            testLinks: [
                CTOWorkerLink(title: "Preview", target: "http://localhost:3000"),
                CTOWorkerLink(title: "Demo.app", target: appBundle.path),
            ],
            screenshots: [CTOWorkerScreenshot(path: shot.path, title: "Rendu")]
        )

        var openedURLs: [URL] = []
        let card = CTOWorkerCardRowView(worker: worker)
        card.onOpenURL = { openedURLs.append($0) }

        XCTAssertFalse(card.proofStrip.isHidden)
        XCTAssertEqual(card.proofStrip.linkButtons.count, 2)
        XCTAssertEqual(card.proofStrip.screenshotViews.count, 1)

        card.proofStrip.linkButtons[0].performClick(nil)
        card.proofStrip.linkButtons[1].performClick(nil)
        XCTAssertTrue(card.proofStrip.screenshotViews[0].accessibilityPerformPress())
        XCTAssertEqual(openedURLs, [
            URL(string: "http://localhost:3000")!,
            appBundle,
            shot,
        ])

        // Inspector also displays proofStrip and forwards clicks
        var inspectorOpened: [URL] = []
        let inspector = CTOWorkerInspectorController(worker: worker)
        inspector.onOpenURL = { inspectorOpened.append($0) }
        _ = inspector.view

        XCTAssertFalse(inspector.proofStrip.isHidden)
        XCTAssertEqual(inspector.proofStrip.linkButtons.count, 2)
        XCTAssertEqual(inspector.proofStrip.screenshotViews.count, 1)

        inspector.proofStrip.linkButtons[0].performClick(nil)
        XCTAssertTrue(inspector.proofStrip.screenshotViews[0].accessibilityPerformPress())
        XCTAssertEqual(inspectorOpened, [
            URL(string: "http://localhost:3000")!,
            shot,
        ])
    }
}
