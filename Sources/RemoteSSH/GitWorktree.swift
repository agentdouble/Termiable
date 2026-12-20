import AppUI
import Foundation

public struct IsolatedWorkspace: Codable, Equatable, Sendable {
    public let path: String
    public let rootPath: String
    public let branch: String
    public let baseCommit: String

    public init(path: String, rootPath: String, branch: String, baseCommit: String) {
        self.path = path
        self.rootPath = rootPath
        self.branch = branch
        self.baseCommit = baseCommit
    }
}

/// Creates local worktrees without changing the source checkout or copying local secrets.
public enum GitWorktree {
    public struct Creation: Decodable, Sendable {
        public let workspace: IsolatedWorkspace
        public let sourceHasChanges: Bool

        public init(workspace: IsolatedWorkspace, sourceHasChanges: Bool) {
            self.workspace = workspace
            self.sourceHasChanges = sourceHasChanges
        }
    }

    public struct Failure: LocalizedError, Sendable {
        public let message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public static func create(projectPath: String, projectID: UUID, sessionID: UUID, under root: URL) throws -> Creation {
        let repository: String
        do { repository = try git(["rev-parse", "--show-toplevel"], in: projectPath) }
        catch { throw Failure(message: "This folder is not an accessible Git repository.") }

        let commit: String
        do { commit = try git(["rev-parse", "--verify", "HEAD^{commit}"], in: repository) }
        catch { throw Failure(message: "Commit the initial version of this repository before creating an isolated terminal.") }

        let prefix = try git(["rev-parse", "--show-prefix"], in: projectPath)
        if !prefix.isEmpty {
            let tree = String(prefix.dropLast())
            guard (try? git(["cat-file", "-t", "\(commit):\(tree)"], in: repository)) == "tree" else {
                throw Failure(message: "This project folder has no committed version to copy yet.")
            }
        }
        let sourceHasChanges = !(try git(["status", "--porcelain"], in: repository)).isEmpty
        let parent = root.appendingPathComponent(projectID.uuidString, isDirectory: true)
            .appendingPathComponent(sessionID.uuidString, isDirectory: true)
        let destination = parent.appendingPathComponent(URL(fileURLWithPath: repository).lastPathComponent,
                                                       isDirectory: true)
        let branch = "termish/\(sessionID.uuidString.lowercased())"
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try git(["worktree", "add", "-b", branch, "--", destination.path, commit], in: repository)
        let workspace = IsolatedWorkspace(path: destination.appendingPathComponent(prefix).path,
                                          rootPath: destination.path, branch: branch, baseCommit: commit)
        return Creation(workspace: workspace, sourceHasChanges: sourceHasChanges)
    }

    public static let defaultGitTimeout: TimeInterval = 60

    @discardableResult
    public static func git(_ arguments: [String], in directory: String) throws -> String {
        try runGit(arguments, in: directory)
    }

    @discardableResult
    public static func runGit(
        _ arguments: [String],
        in directory: String,
        executableURL: URL = SubprocessRunner.gitExecutable(),
        timeout: TimeInterval = defaultGitTimeout,
        killGracePeriod: TimeInterval = SubprocessRunner.defaultKillGracePeriod,
        maxStdoutBytes: Int = SubprocessRunner.defaultMaxStdoutBytes,
        maxStderrBytes: Int = SubprocessRunner.defaultMaxStderrBytes
    ) throws -> String {
        let environment = SubprocessRunner.sanitizedGitEnvironment()
        let result: SubprocessRunner.Result
        do {
            result = try SubprocessRunner.run(
                executableURL: executableURL,
                arguments: ["-C", directory] + arguments,
                environment: environment,
                timeout: timeout,
                killGracePeriod: killGracePeriod,
                maxStdoutBytes: maxStdoutBytes,
                maxStderrBytes: maxStderrBytes,
                stdoutOverflow: .fail,
                stderrOverflow: .fail
            )
        } catch let error as SubprocessRunner.Failure {
            switch error {
            case .timedOut:
                throw Failure(message: "Git command timed out.")
            case .outputExceededLimit:
                throw Failure(message: "Git command output exceeded the size limit.")
            case let .launchFailed(message):
                throw Failure(message: message.isEmpty ? "Git could not create the isolated workspace." : message)
            }
        }

        let stdoutText = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard result.terminationStatus == 0 else {
            let stderrText = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackText = stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = !stderrText.isEmpty ? stderrText : fallbackText
            throw Failure(message: message.isEmpty ? "Git could not create the isolated workspace." : message)
        }
        return stdoutText
    }
}
