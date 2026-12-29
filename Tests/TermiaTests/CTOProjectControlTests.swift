import AppKit
import XCTest
import MimpliControlCore
import RemoteSSH
@testable import ChatableModule
@testable import SpacesModule
@testable import Termia

final class CTOProjectControlTests: XCTestCase {
    private var root: URL!
    private var suites: [String] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("cto-project-control-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        try? FileManager.default.removeItem(at: root)
    }

    private func path(_ relative: String) -> String {
        root.appendingPathComponent(relative).path
    }

    private var storeURL: URL {
        root.appendingPathComponent("data/workspace.json")
    }

    private var ctoStore: CTOStateStore {
        CTOStateStore(workspaceStore: WorkspaceStore(url: storeURL))
    }

    @MainActor private func makeController(
        initialDocument: WorkspaceDocument? = nil,
        projectsRoot: String? = nil
    ) throws -> WorkspaceController {
        _ = NSApplication.shared
        let store = WorkspaceStore(url: storeURL)
        if let initialDocument {
            try store.save(initialDocument)
        }
        let suite = "Termiable.CTOProjectControlTests.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TermiaSettings(defaults: defaults)
        let configuredRoot = projectsRoot ?? path("Projects")
        try FileManager.default.createDirectory(atPath: configuredRoot, withIntermediateDirectories: true)
        try settings.setProjectsRoot(configuredRoot)

        let controller = WorkspaceController(settings: settings, store: store)
        _ = controller.view
        controller.loadProjects()
        return controller
    }

    // MARK: - cto_project_list

    @MainActor func testCTOProjectListCoversLocalSSHActiveDisabledExtraAndArchived() async throws {
        let alphaDir = root.appendingPathComponent("Projects/alpha", isDirectory: true)
        let betaDir = root.appendingPathComponent("Projects/beta", isDirectory: true)
        let archivedDir = root.appendingPathComponent("Projects/legacy", isDirectory: true)
        let extraDir = root.appendingPathComponent("Scratch/extra-folder", isDirectory: true)
        for dir in [alphaDir, betaDir, archivedDir, extraDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let radis = SSHConnection(name: "radis", host: "radis.local", projectsRoot: "/srv")
        let alpha = WorkspaceProject(path: alphaDir.path)
        let beta = WorkspaceProject(path: betaDir.path)
        let legacy = WorkspaceProject(path: archivedDir.path)
        legacy.archivedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let remote = WorkspaceProject(path: "/srv/factory", connectionID: radis.id)

        var doc = WorkspaceDocument()
        doc.connections = [radis]
        doc.projects = [alpha, beta, legacy, remote]

        let controller = try makeController(initialDocument: doc)
        defer { controller.stopAll() }
        controller.openCTO()
        let tabID = try XCTUnwrap(controller.detail.cto.chat?.state.id.uuidString)

        // Enable alpha (project) and extraDir (extra CTO folder).
        controller.addCTOFolder(at: alphaDir.path, on: nil)
        controller.addCTOFolder(at: extraDir.path, on: nil)

        let result = try await controller.performControl("mimpli_cto_project_list", arguments: [
            "tab_id": tabID,
        ])
        XCTAssertEqual(result["tab_id"] as? String, tabID)
        XCTAssertEqual(result["enabled_projects_count"] as? Int, 2)
        XCTAssertEqual(result["archived_projects_count"] as? Int, 1)

        let projects = try XCTUnwrap(result["projects"] as? [[String: Any]])
        XCTAssertEqual(projects.count, 5)

        let byName = Dictionary(uniqueKeysWithValues: projects.compactMap { entry -> (String, [String: Any])? in
            guard let name = entry["name"] as? String else { return nil }
            return (name, entry)
        })

        XCTAssertEqual(byName["alpha"]?["target_id"] as? String, alpha.id.uuidString)
        XCTAssertEqual(byName["alpha"]?["path"] as? String, alphaDir.path)
        XCTAssertEqual(byName["alpha"]?["machine"] as? String, MachinePresentation.localName)
        XCTAssertEqual(byName["alpha"]?["enabled"] as? Bool, true)
        XCTAssertEqual(byName["alpha"]?["archived"] as? Bool, false)
        XCTAssertEqual(byName["alpha"]?["is_project"] as? Bool, true)

        XCTAssertEqual(byName["beta"]?["target_id"] as? String, beta.id.uuidString)
        XCTAssertEqual(byName["beta"]?["enabled"] as? Bool, false)
        XCTAssertEqual(byName["beta"]?["archived"] as? Bool, false)

        XCTAssertEqual(byName["factory"]?["target_id"] as? String, remote.id.uuidString)
        XCTAssertEqual(byName["factory"]?["machine"] as? String, "radis")
        XCTAssertEqual(byName["factory"]?["is_local"] as? Bool, false)
        XCTAssertEqual(byName["factory"]?["enabled"] as? Bool, false)
        XCTAssertEqual(byName["factory"]?["archived"] as? Bool, false)

        XCTAssertEqual(byName["extra-folder"]?["is_project"] as? Bool, false)
        XCTAssertEqual(byName["extra-folder"]?["enabled"] as? Bool, true)
        XCTAssertEqual(byName["extra-folder"]?["archived"] as? Bool, false)

        XCTAssertEqual(byName["legacy"]?["target_id"] as? String, legacy.id.uuidString)
        XCTAssertEqual(byName["legacy"]?["enabled"] as? Bool, false)
        XCTAssertEqual(byName["legacy"]?["archived"] as? Bool, true)
        XCTAssertNotNil(byName["legacy"]?["archived_at"] as? String)
    }

    // MARK: - cto_project_search

    @MainActor func testCTOProjectSearchLocalAndGitHubAndSpecParsing() async throws {
        // Build isolated local search tree:
        // Projects/
        //   termiable-app/.git  (git repo, depth 1, already registered & enabled)
        //   termiable-app/node_modules/termiable-fake (must be ignored!)
        //   container/nested-termia (depth 2 inside non-git container)
        // Pilotage/
        //   client-portal (depth 1)
        let projectsRoot = root.appendingPathComponent("Projects", isDirectory: true)
        let pilotageRoot = root.appendingPathComponent("Pilotage", isDirectory: true)
        let repoDir = projectsRoot.appendingPathComponent("termiable-app", isDirectory: true)
        let ignoredDir = repoDir.appendingPathComponent("node_modules/termiable-fake", isDirectory: true)
        let nestedDir = projectsRoot.appendingPathComponent("container/nested-termia", isDirectory: true)
        let portalDir = pilotageRoot.appendingPathComponent("client-portal", isDirectory: true)
        for dir in [repoDir, repoDir.appendingPathComponent(".git"), ignoredDir, nestedDir, portalDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        var doc = WorkspaceDocument()
        let existingProject = WorkspaceProject(path: repoDir.path)
        doc.projects = [existingProject]

        let controller = try makeController(initialDocument: doc, projectsRoot: projectsRoot.path)
        defer { controller.stopAll() }
        controller.openCTO()
        controller.addCTOFolder(at: repoDir.path, on: nil)
        let tabID = try XCTUnwrap(controller.detail.cto.chat?.state.id.uuidString)

        controller.ctoProjectSearchRootsProvider = { [projectsRoot.path, pilotageRoot.path] }
        controller.ctoGitHubSearchRunner = { query, _ in
            [
                CTOGitHubRepoCandidate(
                    name: "termia-mobile",
                    fullName: "agentdouble/termia-mobile",
                    url: "https://github.com/agentdouble/termia-mobile",
                    description: "Matched \(query)",
                    isPrivate: true,
                    updatedAt: "2026-12-28T10:00:00Z"
                ),
            ]
        }

        // 1. Local-only search
        let localOnly = try await controller.performControl("mimpli_cto_project_search", arguments: [
            "tab_id": tabID,
            "query": "termia",
            "source": "local",
        ])
        let localHits = try XCTUnwrap(localOnly["local"] as? [[String: Any]])
        XCTAssertEqual(localHits.map { $0["name"] as? String }, ["termiable-app", "nested-termia"])
        XCTAssertEqual(localHits[0]["is_git_repo"] as? Bool, true)
        XCTAssertEqual(localHits[0]["already_added"] as? Bool, true)
        XCTAssertEqual(localHits[0]["target_id"] as? String, existingProject.id.uuidString)
        XCTAssertEqual(localHits[0]["enabled"] as? Bool, true)
        XCTAssertNotNil(localHits[0]["modified_at"] as? String)
        XCTAssertEqual(localHits[1]["already_added"] as? Bool, false)
        XCTAssertEqual((localOnly["github"] as? [[String: Any]])?.count, 0)

        // 2. Combined source: all
        let combined = try await controller.performControl("mimpli_cto_project_search", arguments: [
            "tab_id": tabID,
            "query": "termia",
            "source": "all",
        ])
        XCTAssertEqual(combined["github_available"] as? Bool, true)
        let githubHits = try XCTUnwrap(combined["github"] as? [[String: Any]])
        XCTAssertEqual(githubHits.count, 1)
        XCTAssertEqual(githubHits[0]["full_name"] as? String, "agentdouble/termia-mobile")
        XCTAssertEqual((combined["results"] as? [[String: Any]])?.count, 3)

        // 3. Graceful degradation when gh fails during source: all
        controller.ctoGitHubSearchRunner = { _, _ in
            throw ControlFailure("gh not logged in")
        }
        let degraded = try await controller.performControl("mimpli_cto_project_search", arguments: [
            "tab_id": tabID,
            "query": "portal",
            "source": "all",
        ])
        XCTAssertEqual(degraded["github_available"] as? Bool, false)
        XCTAssertEqual(degraded["github_error"] as? String, "gh not logged in")
        let portalHits = try XCTUnwrap(degraded["local"] as? [[String: Any]])
        XCTAssertEqual(portalHits.map { $0["name"] as? String }, ["client-portal"])

        // 4. GitHub spec parser coverage
        XCTAssertEqual(try CTOProjectDiscovery.parseGitHubSpec("agentdouble/termia"), CTOGitHubRepoSpec(owner: "agentdouble", repo: "termia"))
        XCTAssertEqual(try CTOProjectDiscovery.parseGitHubSpec("https://github.com/agentdouble/termia.git"), CTOGitHubRepoSpec(owner: "agentdouble", repo: "termia"))
        XCTAssertEqual(try CTOProjectDiscovery.parseGitHubSpec("git@github.com:agentdouble/termia.git"), CTOGitHubRepoSpec(owner: "agentdouble", repo: "termia"))
        XCTAssertThrowsError(try CTOProjectDiscovery.parseGitHubSpec("not-a-repo"))
        XCTAssertThrowsError(try CTOProjectDiscovery.parseGitHubSpec("owner/../escape"))
        XCTAssertThrowsError(try CTOProjectDiscovery.parseGitHubSpec("-bad/repo"))
    }

    // MARK: - cto_project_create

    @MainActor func testCTOProjectCreateBlankFolderUpdatesUIAndPersistsWorkspaceAndCTO() async throws {
        let customParent = root.appendingPathComponent("CustomParent", isDirectory: true)
        try FileManager.default.createDirectory(at: customParent, withIntermediateDirectories: true)

        let controller = try makeController()
        controller.openCTO()
        let tabID = try XCTUnwrap(controller.detail.cto.chat?.state.id.uuidString)

        // 1. Create with explicit parent_path and default enabled: true
        let created = try await controller.performControl("mimpli_cto_project_create", arguments: [
            "tab_id": tabID,
            "name": "nouveau-saas",
            "parent_path": customParent.path,
        ])
        let expectedPath = customParent.appendingPathComponent("nouveau-saas").resolvingSymlinksInPath().standardizedFileURL.path
        XCTAssertEqual(created["name"] as? String, "nouveau-saas")
        XCTAssertEqual(created["path"] as? String, expectedPath)
        XCTAssertEqual(created["enabled"] as? Bool, true)
        XCTAssertEqual(created["archived"] as? Bool, false)
        XCTAssertEqual(created["created"] as? Bool, true)
        XCTAssertEqual(created["enabled_projects_count"] as? Int, 1)
        XCTAssertEqual(controller.activeTab, .cto, "Creating a project from CTO must keep the user on the CTO view")

        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedPath, isDirectory: &isDir) && isDir.boolValue)
        XCTAssertEqual(controller.detail.cto.sidebar.projectButtons.map(\.title), ["nouveau-saas"])
        XCTAssertEqual(controller.detail.cto.sidebar.projectButtons.map(\.isOn), [true])
        XCTAssertEqual(controller.detail.cto.chat?.ctoManager?.targets.map(\.directory), [expectedPath])

        // 2. Create with enabled: false (uses default projectsRoot)
        let createdDisabled = try await controller.performControl("mimpli_cto_project_create", arguments: [
            "tab_id": tabID,
            "name": "brouillon",
            "enabled": false,
        ])
        XCTAssertEqual(createdDisabled["enabled"] as? Bool, false)
        XCTAssertEqual(createdDisabled["enabled_projects_count"] as? Int, 1)
        XCTAssertEqual(controller.activeTab, .cto, "Creating with enabled:false must still stay on CTO view")
        XCTAssertEqual(controller.detail.cto.sidebar.projectButtons.map(\.title), ["nouveau-saas", "brouillon"])
        XCTAssertEqual(controller.detail.cto.sidebar.projectButtons.map(\.isOn), [true, false])

        // 3. Duplicate name at same parent is rejected cleanly
        do {
            _ = try await controller.performControl("mimpli_cto_project_create", arguments: [
                "tab_id": tabID,
                "name": "nouveau-saas",
                "parent_path": customParent.path,
            ])
            XCTFail("Duplicate folder creation should fail")
        } catch {}

        // 4. Verify disk persistence in both workspace.json and cto.json across restart
        let savedDoc = try WorkspaceStore(url: storeURL).load()
        XCTAssertEqual(savedDoc.projects.map(\.name), ["nouveau-saas", "brouillon"])
        let savedCTO = try XCTUnwrap(try ctoStore.load())
        XCTAssertEqual(savedCTO.workspace.conversation.ctoTargets?.map(\.directory), [expectedPath])

        controller.stopAll()
        let reloaded = try makeController()
        defer { reloaded.stopAll() }
        reloaded.openCTO()
        XCTAssertEqual(reloaded.detail.cto.sidebar.projectButtons.map(\.title), ["nouveau-saas", "brouillon"])
        XCTAssertEqual(reloaded.detail.cto.sidebar.projectButtons.map(\.isOn), [true, false])
    }

    // MARK: - cto_project_add

    @MainActor func testCTOProjectAddExistingLocalSSHAndGitHubClone() async throws {
        let existingDir = root.appendingPathComponent("Outside/my-existing-app", isDirectory: true)
        let cloneParent = root.appendingPathComponent("Clones", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloneParent, withIntermediateDirectories: true)

        let radis = SSHConnection(name: "radis", host: "radis.local", projectsRoot: "/srv")
        var doc = WorkspaceDocument()
        doc.connections = [radis]

        let controller = try makeController(initialDocument: doc)
        defer { controller.stopAll() }
        controller.openCTO()
        let tabID = try XCTUnwrap(controller.detail.cto.chat?.state.id.uuidString)

        // 1. Add existing local folder (enabled default true)
        let addedLocal = try await controller.performControl("mimpli_cto_project_add", arguments: [
            "tab_id": tabID,
            "path": existingDir.path,
        ])
        XCTAssertEqual(addedLocal["name"] as? String, "my-existing-app")
        XCTAssertEqual(addedLocal["enabled"] as? Bool, true)
        XCTAssertEqual(addedLocal["cloned"] as? Bool, false)
        XCTAssertEqual(addedLocal["already_existed"] as? Bool, false)
        XCTAssertEqual(controller.activeTab, .cto)

        // 2. Add existing SSH folder via connection_id (enabled: false)
        controller.ctoRemoteFolderResolver = { _, raw in raw }
        let addedRemote = try await controller.performControl("mimpli_cto_project_add", arguments: [
            "tab_id": tabID,
            "path": "/srv/remote-api",
            "connection_id": radis.id.uuidString,
            "enabled": false,
        ])
        XCTAssertEqual(addedRemote["name"] as? String, "remote-api")
        XCTAssertEqual(addedRemote["machine"] as? String, "radis")
        XCTAssertEqual(addedRemote["is_local"] as? Bool, false)
        XCTAssertEqual(addedRemote["enabled"] as? Bool, false)
        XCTAssertEqual(controller.activeTab, .cto)

        // 3. Clone GitHub repository into parent_path via injected clone runner
        final class SpecBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: CTOGitHubRepoSpec?
            func set(_ spec: CTOGitHubRepoSpec) { lock.withLock { value = spec } }
            func get() -> CTOGitHubRepoSpec? { lock.withLock { value } }
        }
        let capturedSpec = SpecBox()
        controller.ctoGitHubCloneRunner = { spec, destination in
            capturedSpec.set(spec)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try "README".write(to: destination.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        }
        let cloned = try await controller.performControl("mimpli_cto_project_add", arguments: [
            "tab_id": tabID,
            "github": "https://github.com/agentdouble/demo-repo.git",
            "parent_path": cloneParent.path,
            "enabled": true,
        ])
        let clonedPath = cloneParent.appendingPathComponent("demo-repo").resolvingSymlinksInPath().standardizedFileURL.path
        XCTAssertEqual(capturedSpec.get(), CTOGitHubRepoSpec(owner: "agentdouble", repo: "demo-repo"))
        XCTAssertEqual(cloned["name"] as? String, "demo-repo")
        XCTAssertEqual(cloned["path"] as? String, clonedPath)
        XCTAssertEqual(cloned["github"] as? String, "agentdouble/demo-repo")
        XCTAssertEqual(cloned["cloned"] as? Bool, true)
        XCTAssertEqual(cloned["enabled"] as? Bool, true)
        XCTAssertEqual(cloned["enabled_projects_count"] as? Int, 2)
        XCTAssertEqual(controller.detail.cto.chat?.ctoManager?.targets.count, 2)

        // 4. Rejects neither or both path/github
        do {
            _ = try await controller.performControl("mimpli_cto_project_add", arguments: ["tab_id": tabID])
            XCTFail("Expected failure when neither path nor github is passed")
        } catch {}
        do {
            _ = try await controller.performControl("mimpli_cto_project_add", arguments: [
                "tab_id": tabID,
                "path": existingDir.path,
                "github": "agentdouble/other",
            ])
            XCTFail("Expected failure when both path and github are passed")
        } catch {}
    }

    // MARK: - cto_project_toggle / cto_project_set_enabled

    @MainActor func testCTOProjectToggleAndSetEnabledSyncLiveCTOAndDiskPersistence() async throws {
        let projDir = root.appendingPathComponent("Projects/widget", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let project = WorkspaceProject(path: projDir.path)
        var doc = WorkspaceDocument()
        doc.projects = [project]

        let controller = try makeController(initialDocument: doc)
        controller.openCTO()
        let tabID = try XCTUnwrap(controller.detail.cto.chat?.state.id.uuidString)

        // Enable via cto_project_set_enabled
        let enabled = try await controller.performControl("mimpli_cto_project_set_enabled", arguments: [
            "tab_id": tabID,
            "target_id": project.id.uuidString,
            "enabled": true,
        ])
        XCTAssertEqual(enabled["enabled"] as? Bool, true)
        XCTAssertEqual(enabled["enabled_projects_count"] as? Int, 1)
        XCTAssertEqual(controller.document.cto?.conversation.ctoTargets?.map(\.id), [project.id])
        XCTAssertEqual(controller.detail.cto.chat?.ctoManager?.targets.map(\.id), [project.id])
        XCTAssertEqual(controller.detail.cto.sidebar.projectButtons.map(\.isOn), [true])

        // Check cto.json persisted enabled state
        let ctoAfterEnable = try XCTUnwrap(try ctoStore.load())
        XCTAssertEqual(ctoAfterEnable.workspace.conversation.ctoTargets?.map(\.id), [project.id])

        // Disable via cto_project_toggle with explicit enabled: false
        let disabled = try await controller.performControl("mimpli_cto_project_toggle", arguments: [
            "tab_id": tabID,
            "target_id": project.id.uuidString,
            "enabled": false,
        ])
        XCTAssertEqual(disabled["enabled"] as? Bool, false)
        XCTAssertEqual(disabled["enabled_projects_count"] as? Int, 0)
        XCTAssertNil(controller.document.cto?.conversation.ctoTargets)
        XCTAssertEqual(controller.detail.cto.chat?.ctoManager?.targets.isEmpty, true)
        XCTAssertEqual(controller.detail.cto.sidebar.projectButtons.map(\.isOn), [false])

        let ctoAfterDisable = try XCTUnwrap(try ctoStore.load())
        XCTAssertNil(ctoAfterDisable.workspace.conversation.ctoTargets)

        controller.stopAll()
    }

    // MARK: - cto_project_archive

    @MainActor func testCTOProjectArchiveAndRestoreUnchecksCTOAndPersists() async throws {
        let projDir = root.appendingPathComponent("Projects/archive-me", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let project = WorkspaceProject(path: projDir.path)
        var doc = WorkspaceDocument()
        doc.projects = [project]

        let controller = try makeController(initialDocument: doc)
        defer { controller.stopAll() }
        controller.openCTO()
        let tabID = try XCTUnwrap(controller.detail.cto.chat?.state.id.uuidString)

        // Enable project first
        _ = try await controller.performControl("mimpli_cto_project_set_enabled", arguments: [
            "tab_id": tabID,
            "target_id": project.id.uuidString,
            "enabled": true,
        ])
        XCTAssertEqual(controller.detail.cto.chat?.ctoManager?.targets.count, 1)

        // Archive -> automatically unchecks from CTO & persists workspace.json + cto.json
        let archived = try await controller.performControl("mimpli_cto_project_archive", arguments: [
            "tab_id": tabID,
            "target_id": project.id.uuidString,
            "archived": true,
        ])
        XCTAssertEqual(archived["archived"] as? Bool, true)
        XCTAssertEqual(archived["enabled"] as? Bool, false)
        XCTAssertEqual(archived["enabled_projects_count"] as? Int, 0)
        XCTAssertEqual(controller.activeTab, .cto)
        XCTAssertEqual(controller.detail.cto.chat?.ctoManager?.targets.isEmpty, true)
        XCTAssertTrue(controller.detail.cto.sidebar.projectButtons.isEmpty)
        XCTAssertEqual(controller.document.ctoArchivedProjects.map(\.id), [project.id])

        let savedAfterArchive = try WorkspaceStore(url: storeURL).load()
        XCTAssertNotNil(savedAfterArchive.projects.first?.archivedAt)
        let savedCTOAfterArchive = try XCTUnwrap(try ctoStore.load())
        XCTAssertNil(savedCTOAfterArchive.workspace.conversation.ctoTargets)

        // Trying to enable an archived project returns a clear error instead of silently failing
        do {
            _ = try await controller.performControl("mimpli_cto_project_set_enabled", arguments: [
                "tab_id": tabID,
                "target_id": project.id.uuidString,
                "enabled": true,
            ])
            XCTFail("Enabling an archived project should fail until restored")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("archivé"))
        }

        // Restore -> reappears in active projects & workspace.json (stays unchecked until enabled)
        let restored = try await controller.performControl("mimpli_cto_project_archive", arguments: [
            "tab_id": tabID,
            "target_id": project.id.uuidString,
            "archived": false,
        ])
        XCTAssertEqual(restored["archived"] as? Bool, false)
        XCTAssertEqual(restored["enabled"] as? Bool, false)
        XCTAssertEqual(controller.activeTab, .cto)
        XCTAssertEqual(controller.detail.cto.sidebar.projectButtons.map(\.title), ["archive-me"])
        XCTAssertTrue(controller.document.ctoArchivedProjects.isEmpty)

        let savedAfterRestore = try WorkspaceStore(url: storeURL).load()
        XCTAssertNil(savedAfterRestore.projects.first?.archivedAt)
    }

    // MARK: - cto_project_remove

    @MainActor func testCTOProjectRemoveRemovesProjectAndExtraFolderWithoutTouchingDisk() async throws {
        let projDir = root.appendingPathComponent("Projects/keep-on-disk", isDirectory: true)
        let extraDir = root.appendingPathComponent("Scratch/keep-extra-on-disk", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)
        let sentinelFile = projDir.appendingPathComponent("important.txt")
        let extraSentinel = extraDir.appendingPathComponent("notes.md")
        try "ne pas supprimer".write(to: sentinelFile, atomically: true, encoding: .utf8)
        try "notes".write(to: extraSentinel, atomically: true, encoding: .utf8)

        let project = WorkspaceProject(path: projDir.path)
        var doc = WorkspaceDocument()
        doc.projects = [project]

        let controller = try makeController(initialDocument: doc)
        defer { controller.stopAll() }
        controller.openCTO()
        let tabID = try XCTUnwrap(controller.detail.cto.chat?.state.id.uuidString)

        controller.addCTOFolder(at: projDir.path, on: nil)
        controller.addCTOFolder(at: extraDir.path, on: nil)
        let extraTargetID = try XCTUnwrap(
            controller.document.ctoSections.flatMap(\.rows).first(where: { !$0.isProject })?.target.id
        )

        // 1. Remove Termiable project
        let removedProject = try await controller.performControl("mimpli_cto_project_remove", arguments: [
            "tab_id": tabID,
            "target_id": project.id.uuidString,
        ])
        XCTAssertEqual(removedProject["removed"] as? Bool, true)
        XCTAssertEqual(removedProject["files_retained"] as? Bool, true)
        XCTAssertEqual(removedProject["is_project"] as? Bool, true)
        XCTAssertEqual(controller.activeTab, .cto)
        XCTAssertTrue(controller.document.projects.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelFile.path), "Disk files must NEVER be deleted")
        XCTAssertEqual(try String(contentsOf: sentinelFile, encoding: .utf8), "ne pas supprimer")

        let savedDoc = try WorkspaceStore(url: storeURL).load()
        XCTAssertTrue(savedDoc.projects.isEmpty)
        let savedCTO = try XCTUnwrap(try ctoStore.load())
        XCTAssertFalse(savedCTO.workspace.conversation.ctoTargets?.contains(where: { $0.id == project.id }) == true)

        // 2. Remove extra CTO-only folder
        let removedExtra = try await controller.performControl("mimpli_cto_project_remove", arguments: [
            "tab_id": tabID,
            "target_id": extraTargetID.uuidString,
        ])
        XCTAssertEqual(removedExtra["removed"] as? Bool, true)
        XCTAssertEqual(removedExtra["files_retained"] as? Bool, true)
        XCTAssertEqual(removedExtra["is_project"] as? Bool, false)
        XCTAssertEqual(removedExtra["enabled_projects_count"] as? Int, 0)
        XCTAssertTrue(controller.detail.cto.sidebar.projectButtons.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extraSentinel.path), "Extra folder files must NEVER be deleted")
    }

    // MARK: - CTO Prompt Exposure

    func testCTOPromptDocumentsAllCTOProjectCommandsAndAutonomousUsage() {
        let tabID = UUID()
        let prompt = CTOPromptBuilder.systemInstructions(
            tabID: tabID,
            rootDirectory: "/tmp/cto",
            projects: [],
            targets: [],
            projectsOnly: true,
            workers: [],
            isRemoteSSH: false
        )

        for command in [
            "mimpli call cto_project_list",
            "mimpli call cto_project_search",
            "mimpli call cto_project_create",
            "mimpli call cto_project_add",
            "mimpli call cto_project_set_enabled",
            "mimpli call cto_project_toggle",
            "mimpli call cto_project_archive",
            "mimpli call cto_project_remove",
        ] {
            XCTAssertTrue(prompt.contains(command), "CTO system prompt should document \(command)")
        }
        XCTAssertTrue(prompt.contains(tabID.uuidString))
        XCTAssertTrue(prompt.contains("sans demander de confirmation inutile"))
        XCTAssertTrue(prompt.contains("ne supprime jamais les fichiers sur le disque"))

        let emptyScope = CTOPromptBuilder.wrapUserPrompt(
            "Ajoute mon projet",
            tabID: tabID,
            rootDirectory: "/tmp/cto",
            projects: [],
            targets: [],
            projectsOnly: true,
            workers: [],
            isRemoteSSH: false,
            includeFullSystemInstructions: false
        )
        XCTAssertTrue(emptyScope.contains("Aucun projet n’est activé"))
        XCTAssertTrue(emptyScope.contains("mimpli call cto_project_*"))
    }
}
