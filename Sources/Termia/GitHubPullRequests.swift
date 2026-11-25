import Darwin
import Foundation

struct GitHubPullRequests {
    struct Summary: Decodable {
        let number: Int
        let title: String
        let isDraft: Bool

        var label: String { "#\(number) \(title)" }
    }

    struct Detail: Decodable {
        let title: String
        let body: String
    }

    enum Failure: LocalizedError {
        case unsupportedRepository, remoteUnavailable, missingCLI, authentication, commandFailed, timedOut, outputTooLarge

        var errorDescription: String? {
            switch self {
            case .unsupportedRepository:
                return "A github.com repository is required. Set the project’s Git origin to a supported GitHub URL."
            case .remoteUnavailable:
                return "Couldn’t read the project’s Git origin. Check the project folder and its machine connection."
            case .missingCLI:
                return "GitHub CLI is required. Install gh on this Mac, then try again."
            case .authentication:
                return "GitHub CLI needs authentication. Run gh auth login --hostname github.com on this Mac, then try again."
            case .commandFailed:
                return "GitHub CLI failed. Check your network and access to the repository, then try again."
            case .timedOut:
                return "GitHub CLI timed out. Check your connection, then try again."
            case .outputTooLarge:
                return "The GitHub CLI response is too large to display."
            }
        }
    }

    struct Project {
        let path: String
        let connectionID: UUID?
        let connection: SSHConnection?

        func repository() throws -> String {
            let arguments = ["remote", "get-url", "origin"]
            let origin: Data
            do {
                if let connection {
                    let path = try SSHConnection.folderPath(path)
                    let directory = path.hasPrefix("~")
                        ? "\"$HOME\"" + ShellQuote.quote(String(path.dropFirst()))
                        : ShellQuote.quote(path)
                    let command = "cd " + directory + " || exit 1; "
                        + ShellQuote.command(["git"] + arguments)
                        + " || case $? in 2|128) ;; *) exit 1 ;; esac"
                    origin = try RemoteExecution.run(connection, command: command, timeout: 12)
                } else {
                    guard connectionID == nil else { throw Failure.remoteUnavailable }
                    var environment = ProcessInfo.processInfo.environment
                    for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_CONFIG"] {
                        environment.removeValue(forKey: key)
                    }
                    let output = try Command.run(URL(fileURLWithPath: "/usr/bin/git"),
                        arguments: arguments, environment: environment, timeout: 5,
                        directory: URL(fileURLWithPath: path, isDirectory: true))
                    switch output.status {
                    case 0: origin = output.data
                    case 2, 128: throw Failure.unsupportedRepository
                    default: throw Failure.remoteUnavailable
                    }
                }
            } catch Failure.unsupportedRepository {
                throw Failure.unsupportedRepository
            } catch {
                throw Failure.remoteUnavailable
            }

            guard let repository = GitHubPullRequests.repository(for: String(decoding: origin, as: UTF8.self)) else {
                throw Failure.unsupportedRepository
            }
            return repository
        }
    }

    let repository: String
    let executable: URL?

    static func repository(for origin: String) -> String? {
        let remote = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if let prefix = ["git@github.com:", "github.com:"].first(where: { remote.lowercased().hasPrefix($0) }) {
            path = String(remote.dropFirst(prefix.count))
        } else {
            guard let url = URLComponents(string: remote), let host = url.host?.lowercased(),
                  url.query == nil, url.fragment == nil else { return nil }
            switch (url.scheme?.lowercased(), host) {
            case ("https", "github.com") where url.port == nil || url.port == 443: break
            case ("ssh", "github.com") where url.port == nil || url.port == 22: break
            case ("ssh", "ssh.github.com") where url.port == 443: break
            default: return nil
            }
            guard url.scheme?.lowercased() != "ssh" || url.user == nil || url.user == "git" else { return nil }
            path = url.path
        }

        let parts = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let name = parts[1].hasSuffix(".git") ? parts[1].dropLast(4) : parts[1]
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard [parts[0], name].allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.unicodeScalars.allSatisfy(allowed.contains)
        }) else { return nil }
        return "github.com/\(parts[0])/\(name)"
    }

    func list() throws -> [Summary] {
        try decode([Summary].self, from: ["list", "--state", "open", "--limit", String(Int32.max),
                                          "--json", "number,title,isDraft"])
    }

    func detail(_ number: Int) throws -> Detail {
        try decode(Detail.self, from: ["view", String(number), "--json", "title,body"])
    }

    func diff(_ number: Int) throws -> String {
        String(decoding: try run(["diff", String(number), "--color", "never"]), as: UTF8.self)
    }

    private func decode<T: Decodable>(_ type: T.Type, from arguments: [String]) throws -> T {
        let data = try run(arguments)
        guard let value = try? JSONDecoder().decode(type, from: data) else { throw Failure.commandFailed }
        return value
    }

    private func run(_ arguments: [String]) throws -> Data {
        guard let gh = executable ?? UsageCommand.executable(named: "gh") else { throw Failure.missingCLI }
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GH_PAGER"] = "cat"
        environment["NO_COLOR"] = "1"
        environment.removeValue(forKey: "GH_FORCE_TTY")
        let output: Command
        do {
            output = try Command.run(gh, arguments: ["pr"] + arguments + ["--repo", repository],
                                     environment: environment, timeout: 20)
        } catch let error as Failure {
            throw error
        } catch {
            throw Failure.commandFailed
        }
        if output.status == 4 || output.diagnostic.contains("gh auth login")
            || output.diagnostic.contains("bad credentials") || output.diagnostic.contains("http 401") {
            throw Failure.authentication
        }
        guard output.status == 0 else { throw Failure.commandFailed }
        return output.data
    }

    private struct Command {
        let status: Int32
        let data: Data
        let diagnostic: String

        static func run(_ executable: URL, arguments: [String], environment: [String: String],
                        timeout: TimeInterval, directory: URL? = nil) throws -> Command {
            let files = FileManager.default
            let folder = files.temporaryDirectory.appendingPathComponent("mimpli-pr-\(UUID())")
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: folder) }
            let output = folder.appendingPathComponent("stdout")
            let errors = folder.appendingPathComponent("stderr")
            try Data().write(to: output)
            try Data().write(to: errors)
            let stdout = try FileHandle(forWritingTo: output)
            defer { try? stdout.close() }
            let stderr = try FileHandle(forWritingTo: errors)
            defer { try? stderr.close() }

            let process = Process()
            let exited = DispatchSemaphore(value: 0)
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            process.currentDirectoryURL = directory ?? folder
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = stdout
            process.standardError = stderr
            process.terminationHandler = { _ in exited.signal() }
            try process.run()
            guard exited.wait(timeout: .now() + timeout) == .success else {
                if process.isRunning { process.terminate() }
                if exited.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                throw Failure.timedOut
            }

            if process.terminationStatus == 0 {
                let reader = try FileHandle(forReadingFrom: output)
                defer { try? reader.close() }
                let maximum = 16 * 1024 * 1024
                let data = try reader.read(upToCount: maximum + 1) ?? Data()
                guard data.count <= maximum else { throw Failure.outputTooLarge }
                return Command(status: 0, data: data, diagnostic: "")
            }
            let reader = try FileHandle(forReadingFrom: errors)
            defer { try? reader.close() }
            let diagnostic = try reader.read(upToCount: 4096) ?? Data()
            return Command(status: process.terminationStatus, data: Data(),
                           diagnostic: String(decoding: diagnostic, as: UTF8.self).lowercased())
        }
    }
}
