import Foundation

public enum AgentUsageSource {
    private static let minimumAgyVersion = (1, 1, 11)

    public static func load(_ agent: SessionAgent) async throws -> AgentUsageSnapshot {
        switch agent {
        case .codex:
            guard let executable = UsageCommand.executable(named: "codex") else { throw AgentUsageError.notInstalled(.codex) }
            // No thread is created and no inference is requested.
            let messages: [[String: Any]] = [
                ["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "mimpli_usage", "version": "1.0"]]],
                ["method": "initialized", "params": [:]],
                ["id": 2, "method": "account/rateLimits/read"],
            ]
            var input = Data()
            for message in messages {
                input.append(try JSONSerialization.data(withJSONObject: message))
                input.append(10)
            }
            return try AgentUsageSnapshot.codex(UsageCommand.run(executable, arguments: ["app-server"],
                                                                 input: input, responseID: 2))
        case .claude:
            let token = try claudeToken()
            var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
            request.timeoutInterval = 15
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mimpli/1.0", forHTTPHeaderField: "User-Agent")
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            let session = URLSession(configuration: configuration, delegate: UsageRedirectGuard(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AgentUsageError.unavailable }
            switch http.statusCode {
            case 200: return try AgentUsageSnapshot.claude(data)
            case 401, 403: throw AgentUsageError.signIn(.claude)
            case 429:
                let delay = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 300
                throw AgentUsageError.rateLimited(Date().addingTimeInterval(max(300, delay)))
            default: throw AgentUsageError.unavailable
            }
        case .agy:
            guard let executable = UsageCommand.executable(named: "agy") else { throw AgentUsageError.notInstalled(.agy) }
            return try loadAgy(executable)
        case .opencode, .pi:
            throw AgentUsageError.unavailable
        }
    }

    public static func loadAgy(_ executable: URL, timeout: TimeInterval = 25,
                        environment baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
                        now: Date = Date()) throws -> AgentUsageSnapshot {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-agy-usage-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        // Prevent unauthenticated print invocations from launching the user's browser.
        for stub in ["open", "xdg-open"] {
            let path = directory.appendingPathComponent(stub).path
            guard FileManager.default.createFile(atPath: path, contents: Data("#!/bin/sh\nexit 1\n".utf8),
                                                 attributes: [.posixPermissions: 0o700]) else {
                throw AgentUsageError.unavailable
            }
        }
        var environment = baseEnvironment
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        environment["PATH"] = directory.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        environment["BROWSER"] = directory.appendingPathComponent("open").path

        // Earlier agy versions could treat slash commands in -p mode as model prompts.
        let versionOutput = try UsageCommand.run(executable, arguments: ["--version"], timeout: min(timeout, 5),
                                                 environment: environment, currentDirectory: directory)
        let versionString = String(decoding: versionOutput, as: UTF8.self)
        guard let version = AgentUsageSnapshot.parseVersion(versionString), version >= minimumAgyVersion else {
            throw AgentUsageError.outdatedCLI(.agy)
        }

        let printSeconds = max(5, Int(timeout) - 3)
        let data = try UsageCommand.run(executable,
                                        arguments: ["-p", "/usage", "--output-format", "json", "--print-timeout", "\(printSeconds)s"],
                                        timeout: timeout,
                                        environment: environment,
                                        currentDirectory: directory) { stderr in
            if AgentUsageSnapshot.isAgySignInMessage(stderr) { return AgentUsageError.signIn(.agy) }
            if AgentUsageSnapshot.isAgyRateLimitMessage(stderr) { return AgentUsageError.rateLimited(now.addingTimeInterval(300)) }
            return nil
        }
        return try AgentUsageSnapshot.agy(data, now: now)
    }

    private static func claudeToken() throws -> String {
        try ClaudeUsageCredentials.load(readSources: readClaudeCredentials) {
            guard let cli = UsageCommand.executable(named: "claude") else { throw AgentUsageError.expiredSession(.claude) }
            // Initializes the existing login, with no conversation, inference,
            // hooks, plugins or MCP servers. Claude Code owns token renewal.
            _ = try UsageCommand.run(cli, arguments: ["--safe-mode", "--init-only", "--settings", "{\"disableAllHooks\":true}"], timeout: 20)
        }
    }

    private static func readClaudeCredentials() -> [Data] {
        // Claude Code on macOS keeps its current login in Keychain; the file can be stale.
        let keychain = try? UsageCommand.run(URL(fileURLWithPath: "/usr/bin/security"),
                                            arguments: ["find-generic-password", "-s", "Claude Code-credentials", "-w"],
                                            timeout: 5)
        let directory = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let file = try? Data(contentsOf: directory.appendingPathComponent(".credentials.json"))
        return [keychain, file].compactMap { $0 }
    }
}

private final class UsageRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
