import AppKit
import Foundation
import SQLite3
import XCTest
@testable import MimpliControlCore
@testable import Termia
@testable import KanbanModule
@testable import SoftwareFactoryModule

final class SoftwareFactoryHubTests: XCTestCase {
    private static let sampleOverviewEnvelopeJSON = """
    {
      "ok": true,
      "schema_version": 1,
      "method": "overview",
      "data": {
        "schema_version": 1,
        "version": {"commit": "8310267", "branch": "feat/agent-settings", "repo": "/Users/radis/Projets/SoftwareFactory"},
        "sf_home": "/Users/radis/.local/state/softwarefactory",
        "bug_severities": ["critical", "high", "medium", "low"],
        "bug_categories": ["logic", "ui-runtime", "security"],
        "service": {
          "enabled": true,
          "loaded": true,
          "plist_installed": true,
          "plist": "/Users/radis/Library/LaunchAgents/com.agentdouble.softwarefactory-kanban.plist",
          "kanban_file": "/Users/radis/.local/state/mimpli/kanban.json",
          "linked_jobs": 4,
          "tickets": 7,
          "paused_all": false,
          "paused_projects": [],
          "auto_merge_all": false,
          "auto_merge_projects": ["mimpli"],
          "error_log_tail": ""
        },
        "allocation": {
          "tasks": 3,
          "tasks_per_project": 2,
          "workers": 2,
          "unblockers": 1,
          "tasks_running": 1,
          "unblockers_running": 0
        },
        "unblock_policy": {
          "enabled": true,
          "auto_fix_sf": true,
          "max_attempts_per_job": 2,
          "cooldown_seconds": 120,
          "max_parallel": 1,
          "sf_repo": "/Users/radis/Projets/SoftwareFactory"
        },
        "projects": [
          {
            "name": "mimpli",
            "repo": "/Users/radis/Projets/mimpli",
            "branch": "sf",
            "available_branches": ["dev", "sf"],
            "ideas": {"enabled": true, "max_ideas": 4, "guidance": "UX et fiabilité"},
            "bug_hunt": true,
            "web_health": false,
            "auto_merge": true,
            "auto_merge_explicit": true,
            "full_auto": true,
            "paused": false,
            "paused_explicit": false,
            "design_configured": false,
            "jobs_total": 12,
            "jobs_active": 1,
            "bugs_open": 1,
            "memory_journeys": 3
          },
          {
            "name": "formable",
            "repo": "/Users/radis/Projets/formable",
            "branch": "dev",
            "available_branches": ["dev"],
            "ideas": {"enabled": false, "max_ideas": 4, "guidance": ""},
            "bug_hunt": false,
            "web_health": true,
            "auto_merge": false,
            "auto_merge_explicit": false,
            "full_auto": false,
            "paused": true,
            "paused_explicit": true,
            "design_configured": true,
            "jobs_total": 5,
            "jobs_active": 0,
            "bugs_open": 0,
            "memory_journeys": 2
          }
        ],
        "jobs": [
          {
            "id": "job-running-1",
            "project": "mimpli",
            "source": "mimpli:abc",
            "state": "running",
            "attempt": 1,
            "title": "Centraliser SF dans Mimpli",
            "request_preview": "Centraliser SF dans Mimpli",
            "candidate": "",
            "feedback": "",
            "is_live": true,
            "paused": false,
            "pr_urls": ["https://github.com/agentdouble/termia/pull/42"],
            "last_event_kind": "worker_started",
            "last_event_time": "2026-12-03T10:00:00Z",
            "cost_usd": 0.42,
            "total_tokens": 125000
          },
          {
            "id": "job-failed-2",
            "project": "formable",
            "source": "manual:xyz",
            "state": "failed",
            "attempt": 2,
            "title": "Export vidéo rapide",
            "request_preview": "Export vidéo rapide",
            "candidate": "abc123",
            "feedback": "Test timeout sur ffmpeg",
            "is_live": false,
            "paused": false,
            "pr_urls": [],
            "last_event_kind": "failed",
            "last_event_time": "2026-12-03T09:15:00Z",
            "cost_usd": 0.15,
            "total_tokens": 42000
          }
        ],
        "merge_queue": [
          {
            "seq": 10,
            "slug": "agentdouble/termia",
            "number": 42,
            "title": "Centraliser SF",
            "head": "deadbeef",
            "mode": "agent",
            "provider": "claude",
            "project": "mimpli",
            "state": "queued",
            "detail": ""
          }
        ],
        "unblock_runs": [
          {
            "id": "ub-1",
            "job_id": "job-failed-2",
            "project": "formable",
            "state": "applied",
            "category": "sf_bug",
            "action": "fix_sf",
            "summary": "Cache npm COW ajouté",
            "sf_commit": "16a6098abcdef",
            "sf_branch": "feat/agent-settings",
            "error": "",
            "created_at": "2026-12-02T22:00:00Z"
          }
        ],
        "qa_runs": [
          {
            "id": "qa-1",
            "project": "mimpli",
            "rev": "dev",
            "sha": "214edc9abcdef",
            "state": "passed",
            "summary": "Aucun bug détecté sur 214edc9",
            "created_at": "2026-12-03T08:00:00Z",
            "report_path": "/tmp/qa-1/report.json"
          }
        ],
        "bugs": [
          {
            "id": "bug-1",
            "project": "mimpli",
            "source": "human",
            "severity": "high",
            "category": "ui-runtime",
            "title": "Bouton de synchro décalé",
            "observed": "Décalage à 220pt",
            "expected": "Aligné sans conflit",
            "file": "ProjectSidebar.swift",
            "escaped": true,
            "status": "open",
            "job_id": "",
            "guardrail": "Vérifier la largeur 220pt dans XCTest",
            "created_at": "2026-12-03T08:30:00Z"
          }
        ],
        "metrics": {
          "project": "all",
          "jobs": {"total": 17, "verified": 14, "verified_first_try": 10, "repaired_then_verified": 4, "failed": 2, "clarify": 0, "active": 1},
          "proofs": {"total": 30, "passed": 28, "failed": 1, "inconclusive": 1, "inconclusive_rate": 3.3, "regression_runs": 12, "regressions_caught": 2},
          "bugs": {"total": 10, "caught_by_sf": 8, "escaped_to_human": 2, "detection_rate": 80.0, "open": 1, "fixed": 9, "guardrails_count": 6},
          "project_memory_journeys": 5,
          "usage": {
            "calls": 42, "input_tokens": 200000, "output_tokens": 50000, "cache_read_tokens": 100000, "cache_creation_tokens": 10000, "cost_usd": 4.25, "duration_seconds": 612.0,
            "by_provider": {
              "agy": {"calls": 30, "input_tokens": 150000, "output_tokens": 40000, "cache_read_tokens": 80000, "cache_creation_tokens": 0, "total_tokens": 270000, "cost_usd": 1.25, "duration_seconds": 400.0},
              "claude": {"calls": 12, "input_tokens": 50000, "output_tokens": 10000, "cache_read_tokens": 20000, "cache_creation_tokens": 10000, "total_tokens": 90000, "cost_usd": 3.00, "duration_seconds": 212.0}
            },
            "by_role": {
              "worker": {"calls": 20, "input_tokens": 120000, "output_tokens": 30000, "cache_read_tokens": 60000, "cache_creation_tokens": 5000, "total_tokens": 215000, "cost_usd": 2.50, "duration_seconds": 350.0}
            }
          }
        }
      }
    }
    """

    private final class RecordedCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(target: KanbanMachineTarget, method: String, params: [String: Any])] = []

        func append(target: KanbanMachineTarget, method: String, payload: Data) {
            let obj = (try? JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
            lock.lock()
            entries.append((target, method, obj))
            lock.unlock()
        }

        func all() -> [(target: KanbanMachineTarget, method: String, params: [String: Any])] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }

    func testClientDecodesOverviewAndRoutesMutations() throws {
        let recorded = RecordedCalls()
        let conn = SSHConnection(name: "radis", host: "radis.local", user: "radis")
        let client = SoftwareFactoryClient(transport: { target, method, payload, _ in
            recorded.append(target: target, method: method, payload: payload)
            if method == "overview" {
                return Data(Self.sampleOverviewEnvelopeJSON.utf8)
            }
            if method == "policy.unblock.set" {
                return Data(#"{"ok":true,"schema_version":1,"method":"policy.unblock.set","data":{"enabled":true,"auto_fix_sf":false,"max_attempts_per_job":3,"cooldown_seconds":90,"max_parallel":2,"sf_repo":""}}"#.utf8)
            }
            return Data(#"{"ok":true,"schema_version":1,"method":"ack","data":{"id":"ok-1","launched":true,"state":"queued"}}"#.utf8)
        })

        let overview = try client.callSync(target: .remote(conn), method: "overview", as: SFOverviewSnapshot.self)
        XCTAssertEqual(overview.version.commit, "8310267")
        XCTAssertTrue(overview.service.loaded)
        XCTAssertEqual(overview.projects.count, 2)
        XCTAssertEqual(overview.jobs.count, 2)
        XCTAssertEqual(overview.mergeQueue.count, 1)
        XCTAssertEqual(overview.unblockRuns.count, 1)
        XCTAssertEqual(overview.qaRuns.count, 1)
        XCTAssertEqual(overview.bugs.count, 1)
        XCTAssertEqual(overview.metrics.bugs.detectionRate, 80.0)
        XCTAssertEqual(overview.metrics.usage.totals.calls, 42)

        let expSubmit = expectation(description: "submit")
        client.submitJob(target: .remote(conn), project: "mimpli", request: "Ajouter tests") { res in
            XCTAssertEqual((try? res.get())?.launched, true)
            expSubmit.fulfill()
        }

        let expUnblock = expectation(description: "unblock-policy")
        client.saveUnblockPolicy(
            target: .local,
            policy: SFUnblockPolicy(enabled: true, autoFixSF: false, maxAttemptsPerJob: 3, cooldownSeconds: 90, maxParallel: 2)
        ) { res in
            let saved = try? res.get()
            XCTAssertEqual(saved?.maxAttemptsPerJob, 3)
            XCTAssertEqual(saved?.autoFixSF, false)
            expUnblock.fulfill()
        }

        let expQA = expectation(description: "qa-run")
        client.runQA(target: .remote(conn), project: "mimpli", staticOnly: true, createKanban: true, createJobs: true) { res in
            XCTAssertEqual((try? res.get())?.launched, true)
            expQA.fulfill()
        }

        wait(for: [expSubmit, expUnblock, expQA], timeout: 5)

        let calls = recorded.all()
        XCTAssertTrue(calls.contains { $0.method == "job.submit" && $0.target == .remote(conn) && ($0.params["project"] as? String) == "mimpli" })
        XCTAssertTrue(calls.contains { $0.method == "policy.unblock.set" && $0.target == .local && ($0.params["max_attempts_per_job"] as? Int) == 3 })
        XCTAssertTrue(calls.contains { $0.method == "qa.run" && $0.target == .remote(conn) && ($0.params["static_only"] as? Bool) == true })
    }

    @MainActor
    func testControllerRendersAllSectionsWithoutAmbiguousLayout() throws {
        let envelope = try JSONDecoder().decode(
            SFRPCEnvelope<SFOverviewSnapshot>.self,
            from: Data(Self.sampleOverviewEnvelopeJSON.utf8)
        )
        let overview = try XCTUnwrap(envelope.data)
        let client = SoftwareFactoryClient(transport: { _, _, _, _ in
            Data(Self.sampleOverviewEnvelopeJSON.utf8)
        })
        let settingsStore = SoftwareFactorySettingsStore(binaryPath: "")
        let controller = SoftwareFactoryController(client: client, settingsStore: settingsStore)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.applySnapshotForTesting(overview)

        for section in SoftwareFactoryController.Section.allCases {
            controller.selectSection(section)
            window.layoutIfNeeded()
            XCTAssertFalse(controller.view.hasAmbiguousLayout, "Ambiguous layout in section \(section)")
        }

        XCTAssertEqual(controller.projectFilter.numberOfItems, 3) // Tous + mimpli + formable
        XCTAssertFalse(controller.pauseAllButton.emphasized)
        XCTAssertTrue(controller.newJobButton.isEnabled)
    }

    @MainActor
    func testControlToolAcceptsFactoryViewAndSwitchesWorkspaceTab() async throws {
        try ControlTools.validate("mimpli_view", arguments: ["view": "factory"])

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sf-hub-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = TermiaSettings(defaults: UserDefaults(suiteName: "sf-hub-\(UUID().uuidString)")!)
        let store = WorkspaceStore(url: tempDir.appendingPathComponent("workspace.json"))
        let kanbanStore = KanbanStore(url: tempDir.appendingPathComponent("kanban.json"))
        let workspace = WorkspaceController(settings: settings, store: store, kanbanStore: kanbanStore)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = workspace
        workspace.loadProjects()

        let result = try await workspace.performControl("mimpli_view", arguments: ["view": "factory"])
        XCTAssertEqual(result["view"] as? String, "factory")
        XCTAssertEqual(workspace.activeTab, .factory)

        // Verify sidebar + detail layout at minimum width has no ambiguity
        window.layoutIfNeeded()
        XCTAssertFalse(workspace.sidebar.view.hasAmbiguousLayout)
        workspace.stopAll()
    }

    @MainActor
    func testLongUnblockAndActivityTextsNeverOverflowViewportOrPushControlsOffscreen() throws {
        let longText = String(
            repeating: "GitHub Actions backend check failed on TestCourseTemplatesMultiTenantIsolation because TRUNCATE CASCADE in auth_isolation_test.go:559 wipes foreign-key tables — ",
            count: 3
        )
        let longJSON = Self.sampleOverviewEnvelopeJSON
            .replacingOccurrences(of: "\"Cache npm COW ajouté\"", with: "\"\(longText)\"")
            .replacingOccurrences(of: "\"Test timeout sur ffmpeg\"", with: "\"\(longText)\"")
            .replacingOccurrences(of: "\"Aucun bug détecté sur 214edc9\"", with: "\"\(longText)\"")
            .replacingOccurrences(of: "\"Vérifier la largeur 220pt dans XCTest\"", with: "\"\(longText)\"")
            .replacingOccurrences(of: "\"error_log_tail\": \"\"", with: "\"error_log_tail\": \"\(longText)\"")
            .replacingOccurrences(of: "\"detail\": \"\"", with: "\"detail\": \"\(longText)\"")

        let envelope = try JSONDecoder().decode(
            SFRPCEnvelope<SFOverviewSnapshot>.self,
            from: Data(longJSON.utf8)
        )
        let overview = try XCTUnwrap(envelope.data)
        let client = SoftwareFactoryClient(transport: { _, _, _, _ in Data(longJSON.utf8) })
        let settingsStore = SoftwareFactorySettingsStore(binaryPath: "")
        let controller = SoftwareFactoryController(client: client, settingsStore: settingsStore)

        for width in [CGFloat(1040), CGFloat(680)] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: 700),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.contentViewController = controller
            controller.applySnapshotForTesting(overview)

            for section in SoftwareFactoryController.Section.allCases {
                controller.selectSection(section)
                window.setContentSize(NSSize(width: width, height: 700))
                window.layoutIfNeeded()

                XCTAssertEqual(controller.view.bounds.width, width, accuracy: 1.0, "Section \(section) stretched root view at width \(width)")
                XCTAssertFalse(controller.view.hasAmbiguousLayout, "Ambiguous layout in section \(section) at width \(width)")

                let tabsRect = controller.sectionTabs.convert(controller.sectionTabs.bounds, to: controller.view)
                XCTAssertGreaterThanOrEqual(tabsRect.minX, 0, "Section tabs clipped on left in \(section) at width \(width)")
                XCTAssertLessThanOrEqual(tabsRect.maxX, width + 1, "Section tabs pushed off-screen on right in \(section) at width \(width)")

                let newJobRect = controller.newJobButton.convert(controller.newJobButton.bounds, to: controller.view)
                XCTAssertLessThanOrEqual(newJobRect.maxX, width + 1, "Top bar right cluster pushed off-screen in \(section) at width \(width)")

                let activeView: NSView
                let expectedMaxWidth: CGFloat
                switch section {
                case .activity: activeView = controller.activityView; expectedMaxWidth = 820
                case .qaBugs: activeView = controller.qaBugsView; expectedMaxWidth = 820
                case .unblocker: activeView = controller.unblockerView; expectedMaxWidth = 820
                case .metrics: activeView = controller.metricsView; expectedMaxWidth = 820
                case .settings: activeView = controller.settingsView; expectedMaxWidth = SettingsLayout.maximumWidth
                }

                XCTAssertLessThanOrEqual(activeView.frame.width, min(expectedMaxWidth, width - 48) + 1, "Section \(section) exceeded max width at window width \(width)")
                let activeRect = activeView.convert(activeView.bounds, to: controller.view)
                XCTAssertGreaterThanOrEqual(activeRect.minX, 23, "Section \(section) left margin broken at width \(width)")
                XCTAssertLessThanOrEqual(activeRect.maxX, width - 23, "Section \(section) overflowed right edge at width \(width)")

                if section == .unblocker {
                    let switches = findViews(in: controller.unblockerView, matching: { $0 is NSSwitch })
                    XCTAssertEqual(switches.count, 2)
                    for sw in switches {
                        let rect = sw.convert(sw.bounds, to: controller.view)
                        XCTAssertGreaterThan(rect.width, 10)
                        XCTAssertLessThanOrEqual(rect.maxX, width - 24, "Unblocker switch pushed off-screen at width \(width)")
                    }
                    let reportButtons = findViews(in: controller.unblockerView, matching: { ($0 as? NSButton)?.title == "Rapport" })
                    XCTAssertEqual(reportButtons.count, 1)
                    if let btn = reportButtons.first {
                        let rect = btn.convert(btn.bounds, to: controller.view)
                        XCTAssertLessThanOrEqual(rect.maxX, width - 24, "Unblocker Rapport button pushed off-screen at width \(width)")
                    }
                    let summaryLabels = findViews(in: controller.unblockerView, matching: {
                        ($0 as? NSTextField)?.stringValue.contains("TestCourseTemplatesMultiTenantIsolation") == true
                    })
                    XCTAssertEqual(summaryLabels.count, 1)
                    if let label = summaryLabels.first {
                        XCTAssertGreaterThan(label.frame.height, 20, "Long unblocker summary should wrap onto 2 lines at width \(width)")
                        let rect = label.convert(label.bounds, to: controller.view)
                        XCTAssertLessThanOrEqual(rect.maxX, width - 24, "Summary label overflowed right edge at width \(width)")
                    }
                }
            }
        }
    }

    @MainActor
    func testRoleTokenSeriesBuilderAndSQLiteHistoryReader() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-usage-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("factory.sqlite3")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let ddl = """
        CREATE TABLE agent_usage(
            seq INTEGER PRIMARY KEY,
            created_at TEXT,
            scope TEXT DEFAULT 'job',
            job_id TEXT DEFAULT '',
            project TEXT DEFAULT '',
            role TEXT NOT NULL,
            task TEXT DEFAULT '',
            provider TEXT DEFAULT '',
            model TEXT DEFAULT '',
            effort TEXT DEFAULT '',
            status TEXT DEFAULT 'ok',
            turns INTEGER DEFAULT 0,
            input_tokens INTEGER DEFAULT 0,
            output_tokens INTEGER DEFAULT 0,
            thinking_tokens INTEGER DEFAULT 0,
            cache_read_tokens INTEGER DEFAULT 0,
            cache_creation_tokens INTEGER DEFAULT 0,
            duration_seconds REAL DEFAULT 0,
            cost_usd REAL DEFAULT 0
        );
        INSERT INTO agent_usage(created_at, project, role, input_tokens, output_tokens, thinking_tokens, cache_read_tokens, cache_creation_tokens, cost_usd) VALUES
          ('2026-12-01T10:05:00.000Z', 'ProjA', 'worker', 100000, 12000, 4000, 500000, 0, 0.4),
          ('2026-12-01T11:15:00.000Z', 'ProjA', 'worker', 150000, 18000, 6000, 900000, 0, 0.7),
          ('2026-12-01T13:20:00.000Z', 'ProjA', 'worker', 220000, 24000, 9000, 1200000, 0, 1.1),
          ('2026-12-01T10:30:00.000Z', 'ProjA', 'reviewer', 20000, 5000, 1200, 250000, 30000, 0.35),
          ('2026-12-01T12:45:00.000Z', 'ProjA', 'reviewer', 35000, 7000, 2100, 400000, 45000, 0.55),
          ('2026-12-01T11:40:00.000Z', 'ProjB', 'coordinator', 80000, 10000, 5000, 300000, 0, 0.25);
        """
        XCTAssertEqual(sqlite3_exec(db, ddl, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let points = try SoftwareFactoryClient.readUsageHistorySQLite(at: dbURL)
        XCTAssertEqual(points.count, 6)

        let perBucket = RoleTokenSeriesBuilder.build(from: points, project: nil, mode: .perBucket)
        XCTAssertEqual(perBucket.map(\.role), ["worker", "reviewer", "coordinator"])
        XCTAssertEqual(perBucket[0].totalCalls, 3)
        XCTAssertEqual(perBucket[0].totalTokens, 100000 + 12000 + 500000 + 150000 + 18000 + 900000 + 220000 + 24000 + 1200000)

        let cumulative = RoleTokenSeriesBuilder.build(from: points, project: nil, mode: .cumulative)
        XCTAssertEqual(cumulative[0].samples.last?.tokens, perBucket[0].totalTokens)
        for i in 1..<cumulative[0].samples.count {
            XCTAssertGreaterThanOrEqual(cumulative[0].samples[i].tokens, cumulative[0].samples[i - 1].tokens)
        }

        let projB = RoleTokenSeriesBuilder.build(from: points, project: "ProjB", mode: .perBucket)
        XCTAssertEqual(projB.map(\.role), ["coordinator"])
        XCTAssertEqual(projB[0].samples.count, 1)

        // Render the charts view inside a real window and verify clean layout.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 820, height: 420))
        WorkspaceTheme.fill(container, color: WorkspaceTheme.canvas)
        let chartsView = SoftwareFactoryRoleChartsView()
        chartsView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(chartsView)
        NSLayoutConstraint.activate([
            chartsView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            chartsView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            chartsView.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
        ])
        chartsView.update(points: points, selectedProject: nil)
        XCTAssertEqual(chartsView.renderedSeries.count, 3)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 420),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.close() }
        window.layoutIfNeeded()
        XCTAssertFalse(chartsView.hasAmbiguousLayout)

        if let outDir = ProcessInfo.processInfo.environment["TERMISH_SF_PREVIEW_DIR"] {
            let previous = NSApp.appearance
            defer { NSApp.appearance = previous; WorkspaceTheme.refresh() }
            for (name, appearance) in [("sf-role-charts-day.png", NSAppearance.Name.aqua),
                                       ("sf-role-charts-night.png", NSAppearance.Name.darkAqua)] {
                NSApp.appearance = NSAppearance(named: appearance)
                WorkspaceTheme.refresh()
                container.layoutSubtreeIfNeeded()
                container.displayIfNeeded()
                let bitmap = try XCTUnwrap(container.bitmapImageRepForCachingDisplay(in: container.bounds))
                container.cacheDisplay(in: container.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
            }
        }
    }

    func testActivitySectionRendersBranchPopupAndFullAutoToggle() throws {
        let data = try XCTUnwrap(Self.sampleOverviewEnvelopeJSON.data(using: .utf8))
        let envelope = try JSONDecoder().decode(SFRPCEnvelope<SFOverviewSnapshot>.self, from: data)
        let snapshot = try XCTUnwrap(envelope.data)

        XCTAssertEqual(snapshot.projects.first?.branch, "sf")
        XCTAssertEqual(snapshot.projects.first?.availableBranches, ["dev", "sf"])
        XCTAssertEqual(snapshot.projects.first?.fullAuto, true)
        XCTAssertEqual(snapshot.projects.last?.branch, "dev")
        XCTAssertEqual(snapshot.projects.last?.fullAuto, false)

        let view = SoftwareFactoryActivitySectionView()
        var toggledFullAuto: (String, Bool)?
        var selectedBranch: (String, String)?
        view.onToggleProjectFullAuto = { toggledFullAuto = ($0, $1) }
        view.onSelectProjectBranch = { selectedBranch = ($0, $1) }
        view.update(snapshot: snapshot, selectedProject: nil)

        let fullAutoBtn = try XCTUnwrap(
            findViews(in: view) { $0.accessibilityIdentifier() == "sf.project.fullAuto.formable" }.first as? NSButton
        )
        fullAutoBtn.performClick(nil)
        XCTAssertEqual(toggledFullAuto?.0, "formable")
        XCTAssertEqual(toggledFullAuto?.1, true)

        let branchPopup = try XCTUnwrap(
            findViews(in: view) { $0.accessibilityIdentifier() == "sf.project.branch.formable" }.first as? NSPopUpButton
        )
        let sfIndex = try XCTUnwrap(
            branchPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == "sf" })
        )
        branchPopup.selectItem(at: sfIndex)
        _ = branchPopup.target?.perform(branchPopup.action, with: branchPopup)
        XCTAssertEqual(selectedBranch?.0, "formable")
        XCTAssertEqual(selectedBranch?.1, "sf")
    }

    @MainActor
    func testServiceStopAndLaunchButtonsRouteToServiceRPC() throws {
        let recorded = RecordedCalls()
        let activeEnvelope = Self.sampleOverviewEnvelopeJSON
        let stoppedEnvelope = Self.sampleOverviewEnvelopeJSON.replacingOccurrences(
            of: "\"loaded\": true",
            with: "\"loaded\": false"
        )
        final class LoadedBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = true
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
            func set(_ next: Bool) { lock.lock(); value = next; lock.unlock() }
        }
        let currentlyLoaded = LoadedBox()
        let client = SoftwareFactoryClient(transport: { target, method, payload, _ in
            recorded.append(target: target, method: method, payload: payload)
            if method == "service.stop" {
                currentlyLoaded.set(false)
                return Data(#"{"ok":true,"schema_version":1,"method":"service.stop","data":{"enabled":true,"loaded":false,"plist_installed":true,"plist":"/tmp/sf.plist","kanban_file":"/tmp/k.json","linked_jobs":0,"tickets":0,"paused_all":false,"paused_projects":[],"auto_merge_all":false,"auto_merge_projects":[],"error_log_tail":""}}"#.utf8)
            }
            if method == "service.start" {
                currentlyLoaded.set(true)
                return Data(#"{"ok":true,"schema_version":1,"method":"service.start","data":{"enabled":true,"loaded":true,"plist_installed":true,"plist":"/tmp/sf.plist","kanban_file":"/tmp/k.json","linked_jobs":0,"tickets":0,"paused_all":false,"paused_projects":[],"auto_merge_all":false,"auto_merge_projects":[],"error_log_tail":""}}"#.utf8)
            }
            return Data((currentlyLoaded.get() ? activeEnvelope : stoppedEnvelope).utf8)
        })

        let controller = SoftwareFactoryController(
            client: client,
            settingsStore: SoftwareFactorySettingsStore(binaryPath: "")
        )
        let activeOverview = try XCTUnwrap(
            JSONDecoder().decode(SFRPCEnvelope<SFOverviewSnapshot>.self, from: Data(activeEnvelope.utf8)).data
        )
        let stoppedOverview = try XCTUnwrap(
            JSONDecoder().decode(SFRPCEnvelope<SFOverviewSnapshot>.self, from: Data(stoppedEnvelope.utf8)).data
        )

        controller.applySnapshotForTesting(activeOverview)
        XCTAssertEqual(controller.serviceToggleButton.title, "Arrêter")
        XCTAssertFalse(controller.serviceToggleButton.emphasized)
        let activityStopBtn = try XCTUnwrap(
            findViews(in: controller.activityView) { $0.accessibilityIdentifier() == "sf.service.stopLaunch" }.first as? NSButton
        )
        XCTAssertEqual(activityStopBtn.title, "Arrêter")

        controller.serviceToggleButton.performClick(nil)
        let stopWait = Date().addingTimeInterval(2.0)
        while Date() < stopWait && !recorded.all().contains(where: { $0.method == "service.stop" }) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(recorded.all().contains { $0.method == "service.stop" })

        controller.applySnapshotForTesting(stoppedOverview)
        XCTAssertEqual(controller.serviceToggleButton.title, "Lancer")
        XCTAssertTrue(controller.serviceToggleButton.emphasized)
        let activityLaunchBtn = try XCTUnwrap(
            findViews(in: controller.activityView) { $0.accessibilityIdentifier() == "sf.service.stopLaunch" }.first as? NSButton
        )
        XCTAssertEqual(activityLaunchBtn.title, "Lancer")

        activityLaunchBtn.performClick(nil)
        let startWait = Date().addingTimeInterval(2.0)
        while Date() < startWait && !recorded.all().contains(where: { $0.method == "service.start" }) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(recorded.all().contains { $0.method == "service.start" })
    }

    func testCallRawJSONHandlesNullScalarAndRPCErrorWithoutCrashing() {
        let client = SoftwareFactoryClient(transport: { _, method, _, _ in
            switch method {
            case "null_data":
                return Data(#"{"ok":true,"schema_version":1,"method":"null_data","data":null}"#.utf8)
            case "scalar_data":
                return Data(#"{"ok":true,"schema_version":1,"method":"scalar_data","data":42}"#.utf8)
            case "rpc_error":
                return Data(#"{"ok":false,"schema_version":1,"method":"rpc_error","data":null,"error":"boom"}"#.utf8)
            default:
                return Data(#"{"ok":true,"data":{"k":"v"}}"#.utf8)
            }
        })

        let expNull = expectation(description: "null")
        client.callRawJSON(target: .local, method: "null_data") { res in
            XCTAssertEqual(try? res.get(), "null")
            expNull.fulfill()
        }

        let expScalar = expectation(description: "scalar")
        client.callRawJSON(target: .local, method: "scalar_data") { res in
            XCTAssertEqual(try? res.get(), "42")
            expScalar.fulfill()
        }

        let expErr = expectation(description: "error")
        client.callRawJSON(target: .local, method: "rpc_error") { res in
            if case .failure(let error) = res {
                XCTAssertTrue(error.localizedDescription.contains("boom"))
            } else {
                XCTFail("Expected RPC error failure")
            }
            expErr.fulfill()
        }

        wait(for: [expNull, expScalar, expErr], timeout: 5)
    }

    @MainActor
    func testUnblockPolicyPollDoesNotOverwriteUnsavedUserEdits() throws {
        let initialSnapshot = try XCTUnwrap(
            JSONDecoder().decode(SFRPCEnvelope<SFOverviewSnapshot>.self, from: Data(Self.sampleOverviewEnvelopeJSON.utf8)).data
        )
        let changedJSON = Self.sampleOverviewEnvelopeJSON.replacingOccurrences(
            of: "\"max_attempts_per_job\": 2",
            with: "\"max_attempts_per_job\": 4"
        )
        let changedSnapshot = try XCTUnwrap(
            JSONDecoder().decode(SFRPCEnvelope<SFOverviewSnapshot>.self, from: Data(changedJSON.utf8)).data
        )

        let section = SoftwareFactoryUnblockerSectionView()
        section.update(snapshot: initialSnapshot, selectedProject: nil)

        let textFields = findViews(in: section) { $0 is NSTextField && ($0 as? NSTextField)?.isEditable == true } as? [NSTextField] ?? []
        XCTAssertFalse(textFields.isEmpty)
        textFields[0].stringValue = "5"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: textFields[0])

        // Polling with the same or updated server policy must not wipe the user's unsaved edit.
        section.update(snapshot: initialSnapshot, selectedProject: nil)
        XCTAssertEqual(textFields[0].stringValue, "5")

        // Resetting on machine switch clears unsaved edits so the new machine's policy displays cleanly.
        section.resetUnsavedPolicyEdits()
        section.update(snapshot: changedSnapshot, selectedProject: nil)
        XCTAssertEqual(textFields[0].stringValue, "4")
    }

    private func findViews(in root: NSView, matching predicate: (NSView) -> Bool) -> [NSView] {
        var found: [NSView] = []
        if predicate(root) { found.append(root) }
        for child in root.subviews {
            found.append(contentsOf: findViews(in: child, matching: predicate))
        }
        return found
    }
}
