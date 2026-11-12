import Foundation

enum AgentUsageSource {
    static func load(_ agent: SessionAgent) async throws -> AgentUsageSnapshot {
        switch agent {
        case .codex:
            guard let executable = UsageCommand.executable(named: "codex") else { throw AgentUsageError.notInstalled }
            // No thread is created and no inference is requested.
            let messages: [[String: Any]] = [
                ["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "termish_usage", "version": "1.0"]]],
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
            request.setValue("Termish/1.0", forHTTPHeaderField: "User-Agent")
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
        }
    }

    private static func claudeToken() throws -> String {
        // Claude Code on macOS keeps its current login in Keychain; the file can be stale.
        let keychain = try? UsageCommand.run(URL(fileURLWithPath: "/usr/bin/security"),
                                            arguments: ["find-generic-password", "-s", "Claude Code-credentials", "-w"],
                                            timeout: 5)
        let directory = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let file = try? Data(contentsOf: directory.appendingPathComponent(".credentials.json"))
        for data in [keychain, file].compactMap({ $0 }) {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let oauth = root["claudeAiOauth"] as? [String: Any],
                  let token = oauth["accessToken"] as? String, !token.isEmpty else { continue }
            if let expiry = oauth["expiresAt"] as? Double, expiry / 1000 <= Date().timeIntervalSince1970 { continue }
            return token
        }
        throw AgentUsageError.signIn(.claude)
    }
}

private final class UsageRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
