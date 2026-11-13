import Foundation

struct IsolatedWorkspace: Codable, Equatable {
    let path: String
    let rootPath: String
    let branch: String
    let baseCommit: String
}

/// Creates local worktrees without changing the source checkout or copying local secrets.
enum GitWorktree {
    struct Creation: Decodable {
        let workspace: IsolatedWorkspace
        let sourceHasChanges: Bool
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func create(projectPath: String, projectID: UUID, sessionID: UUID, under root: URL) throws -> Creation {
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

    @discardableResult
    private static func git(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
                    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX"] {
            environment.removeValue(forKey: key)
        }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard process.terminationStatus == 0 else {
            throw Failure(message: text.isEmpty ? "Git could not create the isolated workspace." : text)
        }
        return text
    }
}
