import CryptoKit
import Foundation

struct SkillManifest: Decodable {
    let schemaVersion: Int
    let skills: [Entry]
    struct Entry: Codable {
        let name: String
        let revision: Int
        let agents: [String]
    }
    static func read(_ directory: URL) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        guard value.schemaVersion == 1, Set(value.skills.map(\.name)).count == value.skills.count,
              value.skills.allSatisfy({ entry in
                  entry.name.range(of: #"^[a-z0-9]+(?:-[a-z0-9]+)*$"#, options: .regularExpression) != nil
                    && entry.revision > 0 && !entry.agents.isEmpty
                    && Set(entry.agents).count == entry.agents.count
                    && entry.agents.allSatisfy { ["codex", "claude"].contains($0) }
              }) else { throw SkillFailure("Invalid bundled skills manifest.") }
        return value
    }
}

struct SkillReceipt: Codable {
    static let filename = ".mimpli-install.json"
    let owner: String
    let name: String
    let revision: Int
    let files: [String: String]

    init(entry: SkillManifest.Entry, files: [String: String]) {
        owner = "mimpli"; name = entry.name; revision = entry.revision; self.files = files
    }
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
    static func read(_ directory: URL, name: String) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appendingPathComponent(filename)))
        guard value.owner == "mimpli", value.name == name else { throw SkillFailure("This skill is not managed by Mimpli.") }
        return value
    }
    static func fingerprints(_ directory: URL) throws -> [String: String] {
        let manager = FileManager.default
        let root = directory.resolvingSymlinksInPath().standardizedFileURL
        var failure: Error?
        guard let iterator = manager.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
                                                errorHandler: { _, error in failure = error; return false }) else {
            throw SkillFailure("Cannot read the skill folder.")
        }
        var files: [String: String] = [:]
        for case let url as URL in iterator {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            guard values.isSymbolicLink != true else { throw SkillFailure("A managed skill contains a symbolic link.") }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(root.path + "/") else { throw SkillFailure("A managed skill file escapes its directory.") }
            let relative = String(path.dropFirst(root.path.count + 1))
            if relative == filename || url.lastPathComponent == ".DS_Store" { continue }
            if values.isRegularFile == true {
                let mode = (try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
                let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
                files[relative] = "\(mode & 0o111):\(digest)"
            }
        }
        if let failure { throw failure }
        guard files["SKILL.md"] != nil else { throw SkillFailure("The skill is missing SKILL.md.") }
        return files
    }
}

public struct SkillFailure: LocalizedError {
    let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
