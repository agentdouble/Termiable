import AppUI
import RemoteSSH
import Foundation
import CryptoKit

public struct ExplorerEntry: Codable, Hashable {
    public let path: String
    public let name: String
    public let directory: Bool
    public var symbolicLink = false

    public static func sorted(_ entries: [Self]) -> [Self] {
        entries.sorted {
            if $0.directory != $1.directory { return $0.directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

public struct ExplorerFile: Equatable {
    public let data: Data
    public var fingerprint: String { Self.fingerprint(data) }
    public static func fingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

/// All paths belong to this filesystem's machine. Never resolve SSH paths on the Mac.
public struct FileExplorerFileSystem {
    public let connection: SSHConnection?
    public static let maximumFileSize = 10 * 1024 * 1024

    public func list(_ path: String) throws -> [ExplorerEntry] {
        if connection != nil { return ExplorerEntry.sorted(try JSONDecoder().decode([ExplorerEntry].self, from: remote("list", path))) }
        let urls = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return ExplorerEntry.sorted(try urls.filter { $0.lastPathComponent != ".DS_Store" && $0.lastPathComponent != ".git" }.map {
            let values = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isSymlink = values.isSymbolicLink == true
            var isDirectory = values.isDirectory == true
            if isSymlink && !isDirectory {
                var targetIsDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: $0.path, isDirectory: &targetIsDir) {
                    isDirectory = targetIsDir.boolValue
                }
            }
            return ExplorerEntry(path: $0.path, name: $0.lastPathComponent,
                                 directory: isDirectory, symbolicLink: isSymlink)
        })
    }

    public func listDirectories(_ paths: [String]) throws -> [Result<[ExplorerEntry], Error>] {
        struct Listing: Decodable {
            let entries: [ExplorerEntry]?
            let error: String?
        }
        guard connection != nil, paths.count > 1 else {
            return paths.map { path in Result { try list(path) } }
        }
        let response = try remote("list-directories", ".", input: JSONEncoder().encode(paths))
        let listings = try JSONDecoder().decode([Listing].self, from: response)
        guard listings.count == paths.count else { throw RemoteFailure("The directory listing is incomplete.") }
        return listings.map { listing in
            if let entries = listing.entries { return .success(ExplorerEntry.sorted(entries)) }
            return .failure(RemoteFailure(listing.error ?? "The directory listing is incomplete."))
        }
    }

    public func read(_ path: String) throws -> ExplorerFile {
        if connection != nil { return ExplorerFile(data: try remote("read", path)) }
        let attributes = try FileManager.default.attributesOfItem(atPath: URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw RemoteFailure("This item is not a regular file.")
        }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumFileSize + 1) ?? Data()
        guard data.count <= Self.maximumFileSize else { throw RemoteFailure("This file is larger than 10 MB. Open it in its default application.") }
        return ExplorerFile(data: data)
    }

    public func write(_ path: String, data: Data, expected: String) throws {
        if connection != nil { _ = try remote("write", path, extra: expected, input: data); return }
        guard try read(path).fingerprint == expected else { throw RemoteFailure("The file changed on disk. Your edits are kept; reopen the disk version before saving.") }
        // Resolve links so saving through one never replaces the link itself.
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        try data.write(to: url, options: .atomic)
        if let mode = attributes[.posixPermissions] { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
    }

    public static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw RemoteFailure("Enter a file or folder name without a slash.")
        }
    }

    public func create(in parent: String, name: String, directory: Bool) throws -> String {
        try Self.validateName(name)
        let path = URL(fileURLWithPath: parent).appendingPathComponent(name).path
        if connection != nil { _ = try remote(directory ? "mkdir" : "create", path); return path }
        if directory { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false) }
        else {
            // withoutOverwriting also protects against a simultaneous create.
            try Data().write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
        return path
    }

    public func move(_ path: String, to destination: String) throws {
        guard destination != path, !destination.hasPrefix(path + "/") else { throw RemoteFailure("Choose a different destination.") }
        if connection != nil { _ = try remote("move", path, extra: destination); return }
        try FileManager.default.moveItem(atPath: path, toPath: destination)
    }

    public func trash(_ path: String) throws {
        if connection != nil { _ = try remote("trash", path); return }
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }

    public func remoteDirectories(panes: [UUID], fallback: String) throws -> [String] {
        guard connection != nil else { return [fallback] }
        return try JSONDecoder().decode([String].self, from: remote("roots", fallback, extra: panes.map { $0.uuidString.lowercased() }.joined(separator: ",")))
    }

    private func remote(_ action: String, _ path: String, extra: String = "", input: Data? = nil) throws -> Data {
        guard let connection else { throw RemoteFailure("No SSH connection.") }
        return try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", Self.script, action, path, extra]), input: input)
    }

    private static var script: String { RemotePythonScripts.source(named: "fs.py") }
}
