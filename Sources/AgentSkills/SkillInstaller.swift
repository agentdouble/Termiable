import Darwin
import Foundation

public struct SkillInstallation: Codable {
    public let agent: String
    public let skill: String
    public let path: String
    public let status: String
    public let message: String?
}

/// Bundled product skills, independent of a user's personal skill catalog.
public struct SkillInstaller {
    public let home: URL
    public let root: URL
    private let manager = FileManager.default

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
        root = home.appendingPathComponent("Library/Application Support/Mimpli/AgentIntegration", isDirectory: true)
    }

    public func install(bundledAt source: URL, channel: String, helper: URL) throws -> [SkillInstallation] {
        guard ["dev", "prod"].contains(channel), manager.isExecutableFile(atPath: helper.path) else {
            throw SkillFailure("The Mimpli CLI helper is unavailable.")
        }
        let manifest = try SkillManifest.read(source)
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(root.appendingPathComponent("install.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { flock(fd, LOCK_UN); close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        let runtimes = root.appendingPathComponent("runtimes", isDirectory: true)
        try manager.createDirectory(at: runtimes, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: ["helper": helper.path], format: .xml, options: 0)
        try data.write(to: runtimes.appendingPathComponent(channel + ".plist"), options: .atomic)
        var result: [SkillInstallation] = []
        for entry in manifest.skills {
            let package = source.appendingPathComponent(entry.name, isDirectory: true)
            let files = try SkillReceipt.fingerprints(package)
            for agent in entry.agents {
                let destination = agentRoot(agent).appendingPathComponent(entry.name, isDirectory: true)
                do {
                    let status = try install(entry, from: package, files: files, at: destination)
                    result.append(.init(agent: agent, skill: entry.name, path: destination.path, status: status, message: nil))
                } catch {
                    result.append(.init(agent: agent, skill: entry.name, path: destination.path, status: "conflict", message: error.localizedDescription))
                }
            }
        }
        return result
    }

    public func status(bundledAt source: URL? = nil) -> [SkillInstallation] {
        var result: [SkillInstallation] = []
        let expected = source.flatMap { try? SkillManifest.read($0) }
        for agent in ["codex", "claude"] {
            let folder = agentRoot(agent)
            let entries = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            let names = Set(entries.compactMap { (try? SkillReceipt.read($0, name: $0.lastPathComponent))?.name })
                .union(expected?.skills.filter { $0.agents.contains(agent) }.map(\.name) ?? [])
            for name in names.sorted() {
                let url = folder.appendingPathComponent(name)
                guard let receipt = try? SkillReceipt.read(url, name: name) else {
                    let present = manager.fileExists(atPath: url.path) || (try? manager.destinationOfSymbolicLink(atPath: url.path)) != nil
                    result.append(.init(agent: agent, skill: name, path: url.path, status: present ? "conflict" : "missing", message: present ? "An existing personal skill was preserved." : nil))
                    continue
                }
                let unchanged = (try? SkillReceipt.fingerprints(url)) == receipt.files
                result.append(.init(agent: agent, skill: receipt.name, path: url.path,
                                    status: unchanged ? "current" : "modified", message: unchanged ? nil : "Local edits are preserved."))
            }
        }
        return result
    }

    private func agentRoot(_ agent: String) -> URL {
        home.appendingPathComponent(agent == "codex" ? ".agents/skills" : ".claude/skills", isDirectory: true)
    }

    private func install(_ entry: SkillManifest.Entry, from source: URL, files: [String: String], at link: URL) throws -> String {
        // Skill managers may replace a folder with a symlink to their catalog.
        // Update that copy only when our receipt and every owned byte still match.
        let destination = link.resolvingSymlinksInPath().standardizedFileURL
        let exists = manager.fileExists(atPath: link.path)
        if !exists, (try? manager.destinationOfSymbolicLink(atPath: link.path)) != nil {
            throw SkillFailure("An existing broken skill link was preserved.")
        }
        if exists {
            guard let installed = try? SkillReceipt.read(destination, name: entry.name) else {
                throw SkillFailure("An existing personal skill was preserved.")
            }
            guard try SkillReceipt.fingerprints(destination) == installed.files else {
                throw SkillFailure("Local skill edits were preserved.")
            }
            if installed.revision > entry.revision { return "newer" }
            if installed.revision == entry.revision {
                guard installed.files == files else { throw SkillFailure("A different skill with the same revision was preserved.") }
                // Canonical JSON also repairs receipts written by older installers:
                // catalog managers compare complete copies byte for byte.
                let receipt = destination.appendingPathComponent(SkillReceipt.filename)
                let canonical = try installed.encoded()
                if try Data(contentsOf: receipt) != canonical { try canonical.write(to: receipt, options: .atomic) }
                return "current"
            }
        }
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".mimpli-skill-\(UUID().uuidString)")
        let backup = parent.appendingPathComponent(".mimpli-previous-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: staging) }
        try manager.copyItem(at: source, to: staging)
        let receipt = SkillReceipt(entry: entry, files: files)
        try receipt.encoded().write(to: staging.appendingPathComponent(SkillReceipt.filename), options: .atomic)
        if exists { try manager.moveItem(at: destination, to: backup) }
        do { try manager.moveItem(at: staging, to: destination) }
        catch {
            if exists { try manager.moveItem(at: backup, to: destination) }
            throw error
        }
        if exists { try manager.removeItem(at: backup) }
        return exists ? "updated" : "installed"
    }
}
