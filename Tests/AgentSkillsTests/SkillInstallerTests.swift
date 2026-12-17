import Foundation
import XCTest
@testable import AgentSkills

final class SkillInstallerTests: XCTestCase {
    private var temporary: URL!
    private var home: URL!
    private var source: URL!
    private var helper: URL!

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("Mimpli Skill Tests \(UUID())").resolvingSymlinksInPath()
        home = temporary.appendingPathComponent("home")
        source = temporary.appendingPathComponent("bundle/Skills")
        helper = temporary.appendingPathComponent("App With Spaces/MimpliControl")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nprintf '%s\\n' \"$@\"\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repository.appendingPathComponent("skills"), to: source)
        // Update fixtures always start at revision 1, independently of the shipped skill.
        try revision(1, body: String(contentsOf: source.appendingPathComponent("mimpli/SKILL.md"), encoding: .utf8))
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: temporary) }

    private var codex: URL { home.appendingPathComponent(".agents/skills/mimpli") }
    private var claude: URL { home.appendingPathComponent(".claude/skills/mimpli") }
    private func install(_ channel: String = "dev") throws -> [SkillInstallation] {
        try SkillInstaller(home: home).install(bundledAt: source, channel: channel, helper: helper)
    }
    private func revision(_ number: Int, body: String) throws {
        let manifest: [String: Any] = ["schemaVersion": 1, "skills": [["name": "mimpli", "revision": number, "agents": ["codex", "claude"]]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: source.appendingPathComponent("manifest.json"))
        try body.write(to: source.appendingPathComponent("mimpli/SKILL.md"), atomically: true, encoding: .utf8)
    }

    func testFreshInstallIsAutomaticForBothAgentsAndIsIdempotent() throws {
        XCTAssertEqual(try install().map(\.status), ["installed", "installed"])
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: codex.appendingPathComponent("scripts/mimpli").path))
        XCTAssertEqual(try Data(contentsOf: codex.appendingPathComponent("SKILL.md")), try Data(contentsOf: claude.appendingPathComponent("SKILL.md")))
        let codexReceipt = codex.appendingPathComponent(SkillReceipt.filename)
        let claudeReceipt = claude.appendingPathComponent(SkillReceipt.filename)
        XCTAssertEqual(try Data(contentsOf: codexReceipt), try Data(contentsOf: claudeReceipt), "Catalogs can compare the complete copies")
        let oldReceipt = try JSONSerialization.jsonObject(with: Data(contentsOf: claudeReceipt))
        try JSONSerialization.data(withJSONObject: oldReceipt, options: [.prettyPrinted]).write(to: claudeReceipt)
        XCTAssertEqual(try install().map(\.status), ["current", "current"])
        XCTAssertEqual(try Data(contentsOf: codexReceipt), try Data(contentsOf: claudeReceipt), "Old receipt formatting is repaired without editing the skill")
        XCTAssertEqual(try install("prod").map(\.status), ["current", "current"])
        for channel in ["dev", "prod"] {
            let runtime = SkillInstaller(home: home).root.appendingPathComponent("runtimes/\(channel).plist")
            let config = try PropertyListSerialization.propertyList(from: Data(contentsOf: runtime), format: nil) as? [String: String]
            XCTAssertEqual(config?["helper"], helper.path)
        }
        XCTAssertEqual(SkillInstaller(home: home).status(bundledAt: source).map(\.status), ["current", "current"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/skills/manifest.json").path))
    }

    func testPersonalSkillsAndLocalEditsSurviveUpdates() throws {
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        try "Personal".write(to: codex.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try install().map(\.status), ["conflict", "installed"])
        XCTAssertEqual(try String(contentsOf: codex.appendingPathComponent("SKILL.md")), "Personal")
        XCTAssertEqual(SkillInstaller(home: home).status(bundledAt: source).first?.status, "conflict")
        let edited = claude.appendingPathComponent("my-notes.md")
        try "Keep this".write(to: edited, atomically: true, encoding: .utf8)
        try revision(2, body: "Second revision")
        XCTAssertEqual(try install().map(\.status), ["conflict", "conflict"])
        XCTAssertEqual(try String(contentsOf: edited), "Keep this")
        XCTAssertEqual(SkillInstaller(home: home).status(bundledAt: source).last?.status, "modified")
    }

    func testManagedUpdatesFollowCatalogLinksAndOlderAppsDoNotDowngrade() throws {
        _ = try install()
        let catalog = temporary.appendingPathComponent("personal-catalog/mimpli")
        try FileManager.default.createDirectory(at: catalog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: codex, to: catalog)
        try FileManager.default.createSymbolicLink(at: codex, withDestinationURL: catalog)
        try revision(2, body: "Second revision")
        XCTAssertEqual(try install().map(\.status), ["updated", "updated"])
        XCTAssertEqual(try String(contentsOf: catalog.appendingPathComponent("SKILL.md")), "Second revision")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: codex.path), catalog.path)
        try revision(1, body: "Old application")
        XCTAssertEqual(try install("prod").map(\.status), ["newer", "newer"])
        XCTAssertEqual(try String(contentsOf: catalog.appendingPathComponent("SKILL.md")), "Second revision")
        try revision(2, body: "Different content with the same version")
        XCTAssertEqual(try install().map(\.status), ["conflict", "conflict"])
    }

    func testUnsafePackagesAndUnownedBrokenLinksArePreserved() throws {
        try FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: codex.path, withDestinationPath: temporary.appendingPathComponent("missing").path)
        XCTAssertEqual(try install().first?.status, "conflict")
        XCTAssertNotNil(try FileManager.default.destinationOfSymbolicLink(atPath: codex.path))
        let manifest: [String: Any] = ["schemaVersion": 1, "skills": [["name": "../escape", "revision": 1, "agents": ["codex"]]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: source.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try install())
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".agents/escape").path))
    }

    func testInstalledLauncherFindsTheSelectedAppFromAnyDirectory() throws {
        _ = try install()
        let process = Process(), output = Pipe()
        process.executableURL = codex.appendingPathComponent("scripts/mimpli")
        process.arguments = ["--dev", "state", "spaces"]
        process.currentDirectoryURL = temporary
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardOutput = output
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "--dev\nstate\nspaces\n")
    }

    func testFingerprintsRejectSymlinkNamedDSStoreOrReceipt() throws {
        let dir = temporary.appendingPathComponent("symlink-skill")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "# skill\n".write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let outside = temporary.appendingPathComponent("secret.txt")
        try "secret".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(".DS_Store"), withDestinationURL: outside)
        XCTAssertThrowsError(try SkillReceipt.fingerprints(dir))
    }
}
