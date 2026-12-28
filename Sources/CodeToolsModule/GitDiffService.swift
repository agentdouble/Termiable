import AppUI
import RemoteSSH
import Darwin
import Foundation

/// Fetches Git status and unified diffs locally or over SSH without acquiring optional Git locks.
public struct GitDiffService {
    public let connection: SSHConnection?
    public static let maxDiffBytes = 4 * 1024 * 1024

    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public func snapshot(directories: [String], remotePanes: [UUID] = [], preferredRoot: String? = nil, scope: GitDiffScope) throws -> GitDiffSnapshot {
        if connection != nil {
            return try remoteSnapshot(directories: directories, remotePanes: remotePanes, preferredRoot: preferredRoot, scope: scope)
        }
        return try localSnapshot(directories: directories, preferredRoot: preferredRoot, scope: scope)
    }

    public func stage(path: String, in repoRoot: String) throws {
        if connection != nil {
            _ = try runRemote(action: "stage", repoRoot: repoRoot, extra: path)
            return
        }
        _ = try runGit(["add", "--", path], in: repoRoot, allowOptionalLocks: true)
    }

    public func unstage(path: String, oldPath: String? = nil, hasHead: Bool, in repoRoot: String) throws {
        var paths = [path]
        if let oldPath, !oldPath.isEmpty, oldPath != path {
            paths.append(oldPath)
        }
        if connection != nil {
            let payload = try JSONSerialization.data(withJSONObject: [
                "paths": paths,
                "hasHead": hasHead,
            ])
            _ = try runRemote(action: "unstage", repoRoot: repoRoot, input: payload)
            return
        }
        if hasHead {
            _ = try runGit(["reset", "HEAD", "--"] + paths, in: repoRoot, allowOptionalLocks: true)
        } else {
            _ = try runGit(["rm", "--cached", "--"] + paths, in: repoRoot, allowOptionalLocks: true)
        }
    }

    private func localEntryExists(atPath path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    private func trashLocalItem(at url: URL) throws {
        guard localEntryExists(atPath: url.path) else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            // Broken symlinks can occasionally fail Finder trashItem; fall back to unlink.
            var st = stat()
            if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                try FileManager.default.removeItem(at: url)
            } else {
                throw error
            }
        }
    }

    public func discard(file: GitDiffFile, scope: GitDiffScope, hasHead: Bool, in repoRoot: String) throws {
        if connection != nil {
            let payload = try JSONEncoder().encode([
                "path": file.path,
                "oldPath": file.oldPath ?? "",
                "status": file.status.rawValue,
                "scope": scope.rawValue,
                "hasHead": hasHead ? "1" : "0",
            ])
            _ = try runRemote(action: "discard", repoRoot: repoRoot, input: payload)
            return
        }
        let targetURL = URL(fileURLWithPath: repoRoot).appendingPathComponent(file.path)
        if file.status == .untracked {
            try trashLocalItem(at: targetURL)
            return
        }
        switch scope {
        case .staged:
            try unstage(path: file.path, oldPath: file.oldPath, hasHead: hasHead, in: repoRoot)
        case .unstaged:
            _ = try runGit(["checkout", "--", file.path], in: repoRoot, allowOptionalLocks: true)
        case .all:
            if let oldPath = file.oldPath, !oldPath.isEmpty, oldPath != file.path {
                try? unstage(path: file.path, oldPath: oldPath, hasHead: hasHead, in: repoRoot)
                let oldInHead = hasHead && (try? runGit(["cat-file", "-e", "HEAD:\(oldPath)"], in: repoRoot)) != nil
                if oldInHead {
                    _ = try runGit(["checkout", "HEAD", "--", oldPath], in: repoRoot, allowOptionalLocks: true)
                }
                let newInHead = hasHead && (try? runGit(["cat-file", "-e", "HEAD:\(file.path)"], in: repoRoot)) != nil
                if newInHead {
                    _ = try runGit(["checkout", "HEAD", "--", file.path], in: repoRoot, allowOptionalLocks: true)
                } else {
                    try trashLocalItem(at: targetURL)
                }
            } else {
                let existsInHead = hasHead && (try? runGit(["cat-file", "-e", "HEAD:\(file.path)"], in: repoRoot)) != nil
                if existsInHead {
                    _ = try runGit(["checkout", "HEAD", "--", file.path], in: repoRoot, allowOptionalLocks: true)
                } else {
                    try? unstage(path: file.path, hasHead: hasHead, in: repoRoot)
                    try trashLocalItem(at: targetURL)
                }
            }
        }
    }

    // MARK: - Local Git

    private func localSnapshot(directories: [String], preferredRoot: String?, scope: GitDiffScope) throws -> GitDiffSnapshot {
        let uniqueDirs = deduplicated(directories)
        var repos: [GitRepositoryOption] = []
        var seenRoots: Set<String> = []
        for directory in uniqueDirs {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let discovered = discoverLocalRepository(in: directory), seenRoots.insert(discovered.root).inserted else { continue }
            repos.append(discovered)
        }
        guard let active = repos.first(where: { $0.root == preferredRoot }) ?? repos.first else {
            return .notARepository(directories: uniqueDirs, scope: scope)
        }

        let headResult = try? runGit(["rev-parse", "--verify", "--quiet", "--short", "HEAD^{commit}"], in: active.root)
        let headShort = headResult?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasHead = headShort?.isEmpty == false

        let branch: String
        if let sym = try? runGit(["symbolic-ref", "--quiet", "--short", "HEAD"], in: active.root),
           !sym.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            branch = sym.text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let headShort, !headShort.isEmpty {
            branch = "HEAD @ \(headShort)"
        } else {
            branch = "HEAD"
        }

        var ahead = 0
        var behind = 0
        if hasHead, let counts = try? runGit(["rev-list", "--left-right", "--count", "@{upstream}...HEAD"], in: active.root) {
            let parts = counts.text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace)
            if parts.count == 2, let b = Int(parts[0]), let a = Int(parts[1]) {
                behind = b
                ahead = a
            }
        }

        let statusOutput = try runGit(["status", "--porcelain=v1", "-z", "-uall"], in: active.root)
        let entries = GitDiffParser.parseStatusPorcelainZ(statusOutput.data)
        let scopeCounts = GitDiffScopeCounts(
            all: entries.filter { $0.hasStagedChanges || $0.hasUnstagedChanges }.count,
            unstaged: entries.filter(\.hasUnstagedChanges).count,
            staged: entries.filter(\.hasStagedChanges).count
        )

        var diffArgs = ["-c", "core.quotepath=false", "diff", "--no-ext-diff", "--no-color", "-M"]
        var runDiff = true
        switch scope {
        case .staged:
            diffArgs.append("--cached")
        case .unstaged:
            break
        case .all:
            if hasHead {
                diffArgs.append("HEAD")
            } else if let emptyTree = try? runGit(["hash-object", "-t", "tree", "/dev/null"], in: active.root)
                .text.trimmingCharacters(in: .whitespacesAndNewlines), !emptyTree.isEmpty {
                diffArgs.append(emptyTree)
            } else {
                runDiff = false
            }
        }

        var files: [GitDiffFile] = []
        var truncated = false
        if runDiff {
            let diffOutput = try runGit(diffArgs, in: active.root, maxBytes: Self.maxDiffBytes)
            truncated = diffOutput.truncated
            files = GitDiffParser.parseUnifiedDiff(diffOutput.text, entries: entries, scope: scope)
        }

        var seenPaths = Set(files.map(\.path))
        if scope == .all || scope == .unstaged {
            for entry in entries where entry.isUntracked && !seenPaths.contains(entry.path) {
                seenPaths.insert(entry.path)
                files.append(readLocalUntracked(path: entry.path, in: active.root))
            }
        }

        // Include any status entries that match the scope even if git diff emitted no patch (e.g. unmerged/empty).
        for entry in entries where !seenPaths.contains(entry.path) {
            let matches: Bool
            switch scope {
            case .all: matches = entry.hasStagedChanges || entry.hasUnstagedChanges
            case .unstaged: matches = entry.hasUnstagedChanges
            case .staged: matches = entry.hasStagedChanges
            }
            guard matches else { continue }
            seenPaths.insert(entry.path)
            let status = entry.status(for: scope)
            let notice = status == .unmerged ? "Ce fichier contient des conflits de fusion à résoudre." : "Aucun diff textuel n’est disponible."
            files.append(GitDiffFile(
                path: entry.path,
                oldPath: entry.oldPath,
                status: status,
                hasStaged: entry.hasStagedChanges,
                hasUnstaged: entry.hasUnstagedChanges,
                isBinary: false,
                additions: 0,
                deletions: 0,
                hunks: [],
                rawDiff: "",
                notice: notice
            ))
        }

        files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        return GitDiffSnapshot(
            repositories: repos,
            repositoryRoot: active.root,
            gitDir: active.gitDir,
            branch: branch,
            headShort: hasHead ? headShort : nil,
            hasHead: hasHead,
            ahead: ahead,
            behind: behind,
            scope: scope,
            counts: scopeCounts,
            files: files,
            truncated: truncated,
            searchedDirectories: uniqueDirs
        )
    }

    private func discoverLocalRepository(in directory: String) -> GitRepositoryOption? {
        guard let result = try? runGit(["rev-parse", "--show-toplevel", "--git-dir"], in: directory) else { return nil }
        let lines = result.text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count >= 2 else { return nil }
        let root = lines[0]
        let rawGitDir = lines[1]
        let gitDir = rawGitDir.hasPrefix("/")
            ? URL(fileURLWithPath: rawGitDir).standardizedFileURL.path
            : URL(fileURLWithPath: directory).appendingPathComponent(rawGitDir).standardizedFileURL.path
        let name = URL(fileURLWithPath: root).lastPathComponent
        return GitRepositoryOption(root: root, gitDir: gitDir, name: name)
    }

    private func readLocalUntracked(path: String, in repoRoot: String) -> GitDiffFile {
        let url = URL(fileURLWithPath: repoRoot).appendingPathComponent(path)
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let type = attributes[.type] as? FileAttributeType, type == .typeSymbolicLink {
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? ""
                return GitDiffParser.makeUntrackedFileDiff(path: path, data: Data(target.utf8))
            }
            if let size = attributes[.size] as? NSNumber, size.int64Value > Int64(GitDiffParser.maxUntrackedFileBytes) {
                return GitDiffParser.makeUntrackedFileDiff(path: path, data: nil, fileSize: size.int64Value)
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: GitDiffParser.maxUntrackedFileBytes + 1) ?? Data()
            if data.count > GitDiffParser.maxUntrackedFileBytes {
                return GitDiffParser.makeUntrackedFileDiff(path: path, data: nil, fileSize: Int64(data.count))
            }
            return GitDiffParser.makeUntrackedFileDiff(path: path, data: data)
        } catch {
            return GitDiffParser.makeUntrackedFileDiff(path: path, data: nil)
        }
    }

    public static let defaultGitTimeout: TimeInterval = 30

    public struct GitOutput {
        public let data: Data
        public let truncated: Bool
        public var text: String { String(decoding: data, as: UTF8.self) }
    }

    public func runGit(
        _ arguments: [String],
        in directory: String,
        maxBytes: Int = 8 * 1024 * 1024,
        allowOptionalLocks: Bool = false,
        executableURL: URL = SubprocessRunner.gitExecutable(),
        timeout: TimeInterval = Self.defaultGitTimeout,
        killGracePeriod: TimeInterval = SubprocessRunner.defaultKillGracePeriod,
        maxErrorBytes: Int = SubprocessRunner.defaultMaxStderrBytes
    ) throws -> GitOutput {
        let environment = SubprocessRunner.sanitizedGitEnvironment(allowOptionalLocks: allowOptionalLocks)
        let result: SubprocessRunner.Result
        do {
            result = try SubprocessRunner.run(
                executableURL: executableURL,
                arguments: ["-C", directory] + arguments,
                environment: environment,
                timeout: timeout,
                killGracePeriod: killGracePeriod,
                maxStdoutBytes: maxBytes,
                maxStderrBytes: maxErrorBytes,
                stdoutOverflow: .truncate,
                stderrOverflow: .truncate
            )
        } catch let error as SubprocessRunner.Failure {
            switch error {
            case .timedOut:
                throw Failure(message: "La commande Git a dépassé le délai.")
            case .cancelled:
                throw Failure(message: "La commande Git a été annulée.")
            case .outputExceededLimit:
                throw Failure(message: "La sortie de la commande Git dépasse la taille autorisée.")
            case let .launchFailed(message):
                throw Failure(message: message.isEmpty ? "La commande Git n’a pas pu démarrer." : message)
            }
        }

        if !result.stdoutTruncated && result.terminationStatus != 0 {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: message.isEmpty ? "La commande Git a échoué (\(result.terminationStatus))." : message)
        }
        return GitOutput(data: result.stdout, truncated: result.stdoutTruncated)
    }

    private func deduplicated(_ paths: [String]) -> [String] {
        var unique: [String] = []
        for path in paths where !path.isEmpty && !unique.contains(path) {
            unique.append(path)
        }
        return unique
    }

    // MARK: - Remote SSH Git

    private struct RemotePayload: Decodable {
        struct Repo: Decodable { let root: String; let gitDir: String; let name: String }
        struct Untracked: Decodable {
            let path: String
            let base64: String?
            let size: Int64?
        }
        let searched: [String]
        let repositories: [Repo]
        let activeRoot: String?
        let activeGitDir: String?
        let branch: String
        let headShort: String?
        let hasHead: Bool
        let ahead: Int
        let behind: Int
        let statusBase64: String
        let diff: String
        let truncated: Bool
        let untracked: [Untracked]
    }

    private func remoteSnapshot(directories: [String], remotePanes: [UUID], preferredRoot: String?, scope: GitDiffScope) throws -> GitDiffSnapshot {
        let request: [String: Any] = [
            "directories": deduplicated(directories),
            "panes": remotePanes.map { $0.uuidString.lowercased() },
            "preferredRoot": preferredRoot ?? "",
            "scope": scope.rawValue,
            "maxDiffBytes": Self.maxDiffBytes,
            "maxUntrackedBytes": GitDiffParser.maxUntrackedFileBytes,
        ]
        let input = try JSONSerialization.data(withJSONObject: request)
        let data = try runRemote(action: "snapshot", repoRoot: "", input: input)
        let payload = try JSONDecoder().decode(RemotePayload.self, from: data)
        guard let root = payload.activeRoot else {
            return .notARepository(directories: payload.searched, scope: scope)
        }
        let statusData = Data(base64Encoded: payload.statusBase64) ?? Data()
        let entries = GitDiffParser.parseStatusPorcelainZ(statusData)
        let scopeCounts = GitDiffScopeCounts(
            all: entries.filter { $0.hasStagedChanges || $0.hasUnstagedChanges }.count,
            unstaged: entries.filter(\.hasUnstagedChanges).count,
            staged: entries.filter(\.hasStagedChanges).count
        )
        var files = GitDiffParser.parseUnifiedDiff(payload.diff, entries: entries, scope: scope)
        var seenPaths = Set(files.map(\.path))
        if scope == .all || scope == .unstaged {
            for item in payload.untracked where !seenPaths.contains(item.path) {
                seenPaths.insert(item.path)
                let decoded = item.base64.flatMap { Data(base64Encoded: $0) }
                files.append(GitDiffParser.makeUntrackedFileDiff(path: item.path, data: decoded, fileSize: item.size))
            }
        }
        for entry in entries where !seenPaths.contains(entry.path) {
            let matches: Bool
            switch scope {
            case .all: matches = entry.hasStagedChanges || entry.hasUnstagedChanges
            case .unstaged: matches = entry.hasUnstagedChanges
            case .staged: matches = entry.hasStagedChanges
            }
            guard matches else { continue }
            seenPaths.insert(entry.path)
            files.append(GitDiffFile(
                path: entry.path,
                oldPath: entry.oldPath,
                status: entry.status(for: scope),
                hasStaged: entry.hasStagedChanges,
                hasUnstaged: entry.hasUnstagedChanges,
                isBinary: false,
                additions: 0,
                deletions: 0,
                hunks: [],
                rawDiff: "",
                notice: entry.isUnmerged ? "Ce fichier contient des conflits de fusion à résoudre." : "Aucun diff textuel n’est disponible."
            ))
        }
        files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return GitDiffSnapshot(
            repositories: payload.repositories.map { GitRepositoryOption(root: $0.root, gitDir: $0.gitDir, name: $0.name) },
            repositoryRoot: root,
            gitDir: payload.activeGitDir,
            branch: payload.branch,
            headShort: payload.headShort,
            hasHead: payload.hasHead,
            ahead: payload.ahead,
            behind: payload.behind,
            scope: scope,
            counts: scopeCounts,
            files: files,
            truncated: payload.truncated,
            searchedDirectories: payload.searched
        )
    }

    private func runRemote(action: String, repoRoot: String, extra: String = "", input: Data? = nil) throws -> Data {
        guard let connection else { throw Failure(message: "Aucune connexion SSH.") }
        if RemoteExecution.isWindows(connection) {
            throw Failure(message: WindowsRemoteShell.unsupportedFeatureMessage(for: "Le panneau Git Diff distant"))
        }
        return try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", Self.remoteScript, action, repoRoot, extra]), input: input)
    }

    private static var remoteScript: String { RemotePythonScripts.source(named: "git_diff.py") }
}
