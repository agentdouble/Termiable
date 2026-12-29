import AgentsCore
import Foundation

/// Transport protocol used by a configured MCP server.
public enum MCPTransport: String, Codable, Equatable, Sendable {
    case stdio
    case http
    case sse

    public var label: String {
        switch self {
        case .stdio: return "stdio"
        case .http: return "http"
        case .sse: return "sse"
        }
    }
}

/// Which Termiable role(s) will load this MCP server based on the active CTO configuration.
public enum MCPScope: String, Codable, Equatable, Hashable, Sendable {
    case cto
    case workers

    public var label: String {
        switch self {
        case .cto: return "CTO"
        case .workers: return "Workers"
        }
    }
}

/// Read-only summary of a single MCP server entry, guaranteed free of secrets or credentials.
public struct MCPServerEntry: Equatable, Sendable {
    public let name: String
    public let runtime: SessionAgent
    public let scopes: [MCPScope]
    public let transport: MCPTransport
    public let targetSummary: String
    public let isEnabled: Bool
    public let sourcePath: String

    public init(
        name: String,
        runtime: SessionAgent,
        scopes: [MCPScope],
        transport: MCPTransport,
        targetSummary: String,
        isEnabled: Bool,
        sourcePath: String
    ) {
        self.name = name
        self.runtime = runtime
        self.scopes = scopes
        self.transport = transport
        self.targetSummary = targetSummary
        self.isEnabled = isEnabled
        self.sourcePath = sourcePath
    }
}

/// How CTO currently dispatches workers across agent runtimes.
public enum MCPWorkersMode: Equatable, Sendable {
    case fixed(SessionAgent)
    case dynamic([SessionAgent])
    case automatic([SessionAgent])

    public var runtimes: [SessionAgent] {
        switch self {
        case .fixed(let agent): return [agent]
        case .dynamic(let agents), .automatic(let agents): return agents
        }
    }

    public var summary: String {
        switch self {
        case .fixed(let agent):
            return agent.title
        case .dynamic(let agents):
            let list = agents.map(\.title).joined(separator: ", ")
            return "Mode dynamique (\(list))"
        case .automatic(let agents):
            let list = agents.map(\.title).joined(separator: ", ")
            return "Auto (\(list))"
        }
    }
}

/// Active CTO and Workers runtime selection used to attribute MCP servers to CTO vs Workers.
public struct MCPInspectionContext: Equatable, Sendable {
    public let ctoRuntime: SessionAgent
    public let workersMode: MCPWorkersMode

    public var workerRuntimes: [SessionAgent] { workersMode.runtimes }

    public init(ctoRuntime: SessionAgent = .agy, workersMode: MCPWorkersMode) {
        self.ctoRuntime = ctoRuntime
        self.workersMode = workersMode
    }

    public init(ctoRuntime: SessionAgent = .agy, workerSettings: CTOWorkerSettings = CTOWorkerSettings()) {
        self.ctoRuntime = ctoRuntime
        if workerSettings.isDynamic {
            let profiles = workerSettings.profiles(orchestrator: ctoRuntime, snapshots: [:])
            var seen = Set<SessionAgent>()
            let ordered = profiles.map(\.agent).filter { seen.insert($0).inserted }
            self.workersMode = .dynamic(ordered.isEmpty ? [ctoRuntime] : ordered)
        } else if let fixed = workerSettings.agent {
            self.workersMode = .fixed(fixed)
        } else {
            self.workersMode = .automatic(CTOWorkerSettings.selectableAgents)
        }
    }
}

/// Result of a read-only MCP configuration scan.
public struct MCPInspectionSnapshot: Equatable, Sendable {
    public let context: MCPInspectionContext
    public let servers: [MCPServerEntry]

    public init(context: MCPInspectionContext, servers: [MCPServerEntry]) {
        self.context = context
        self.servers = servers
    }

    public var ctoServers: [MCPServerEntry] {
        servers.filter { $0.scopes.contains(.cto) }
    }

    public var workerServers: [MCPServerEntry] {
        servers.filter { $0.scopes.contains(.workers) }
    }

    public func workerServers(for runtime: SessionAgent) -> [MCPServerEntry] {
        workerServers.filter { $0.runtime == runtime }
    }
}

/// Read-only inspector that discovers MCP servers configured for AGY, Claude and Codex
/// without ever reading or exposing environment variables, Authorization headers, API keys or tokens.
public enum MCPServerInspector {
    private static let runtimeOrder: [SessionAgent] = [.agy, .claude, .codex, .opencode, .pi]

    private static let agyConfigRelativePaths: [String] = [
        ".gemini/antigravity/mcp_config.json",
        ".gemini/config/mcp_config.json",
        ".gemini/settings.json",
        ".gemini/antigravity-cli/settings.json",
    ]

    private static let claudeConfigRelativePaths: [String] = [
        ".claude.json",
        ".claude/settings.json",
    ]

    private static let codexConfigRelativePath = ".codex/config.toml"

    private static let openCodeConfigRelativePaths: [String] = [
        ".config/opencode/opencode.jsonc",
        ".config/opencode/opencode.json",
    ]

    private static let piConfigRelativePath = ".pi/agent/mcp.json"

    private static let launcherCommands: Set<String> = [
        "npx", "uvx", "uv", "node", "python", "python3", "bun", "bunx", "deno", "docker", "sh", "bash", "zsh",
    ]

    private static let sensitiveKeywords: [String] = [
        "token", "secret", "key", "password", "passwd", "pwd", "auth", "bearer", "cookie", "credential", "header",
    ]

    private static let secretPrefixes: [String] = [
        "sk-", "pk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "xoxb-", "xoxp-", "xoxa-", "aiza", "eyj", "bearer ",
    ]

    /// Inspects local AGY, Claude and Codex MCP config files under `home` in read-only mode.
    public static func inspect(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        context: MCPInspectionContext = MCPInspectionContext()
    ) -> MCPInspectionSnapshot {
        var entries: [MCPServerEntry] = []

        // AGY
        var seenAgy = Set<String>()
        for relative in agyConfigRelativePaths {
            let url = home.appendingPathComponent(relative)
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let source = displayPath(relative: relative)
            let parsed = parseJSONMCPConfig(data: data, runtime: .agy, sourcePath: source, context: context)
            for item in parsed where seenAgy.insert(item.name).inserted {
                entries.append(item)
            }
        }

        // Claude
        let claudeDisabled = parseClaudeDisabledServerNames(
            data: try? Data(contentsOf: home.appendingPathComponent(".claude/settings.json"))
        )
        var seenClaude = Set<String>()
        for relative in claudeConfigRelativePaths {
            let url = home.appendingPathComponent(relative)
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let source = displayPath(relative: relative)
            let parsed = parseJSONMCPConfig(
                data: data,
                runtime: .claude,
                sourcePath: source,
                context: context,
                disabledNames: claudeDisabled
            )
            for item in parsed where seenClaude.insert(item.name).inserted {
                entries.append(item)
            }
        }

        // Codex
        let codexURL = home.appendingPathComponent(codexConfigRelativePath)
        if let text = try? String(contentsOf: codexURL, encoding: .utf8), !text.isEmpty {
            let source = displayPath(relative: codexConfigRelativePath)
            entries += parseCodexTOML(text, sourcePath: source, context: context)
        }

        // OpenCode
        var seenOpenCode = Set<String>()
        for relative in openCodeConfigRelativePaths {
            let url = home.appendingPathComponent(relative)
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let source = displayPath(relative: relative)
            let parsed = parseOpenCodeMCPConfig(data: data, sourcePath: source, context: context)
            for item in parsed where seenOpenCode.insert(item.name).inserted {
                entries.append(item)
            }
        }

        // Pi
        let piURL = home.appendingPathComponent(piConfigRelativePath)
        if let data = try? Data(contentsOf: piURL), !data.isEmpty {
            let source = displayPath(relative: piConfigRelativePath)
            entries += parseJSONMCPConfig(data: data, runtime: .pi, sourcePath: source, context: context)
        }

        entries.sort { lhs, rhs in
            let li = runtimeOrder.firstIndex(of: lhs.runtime) ?? 99
            let ri = runtimeOrder.firstIndex(of: rhs.runtime) ?? 99
            if li != ri { return li < ri }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return MCPInspectionSnapshot(context: context, servers: entries)
    }

    // MARK: - Pure Parsers (Unit-Tested)

    public static func scopes(for runtime: SessionAgent, context: MCPInspectionContext) -> [MCPScope] {
        var result: [MCPScope] = []
        if context.ctoRuntime == runtime {
            result.append(.cto)
        }
        if context.workerRuntimes.contains(runtime) {
            result.append(.workers)
        }
        return result
    }

    public static func parseJSONMCPConfig(
        data: Data,
        runtime: SessionAgent,
        sourcePath: String,
        context: MCPInspectionContext,
        disabledNames: Set<String> = []
    ) -> [MCPServerEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any] else {
            return []
        }

        let resolvedScopes = scopes(for: runtime, context: context)
        var result: [MCPServerEntry] = []

        for name in servers.keys.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
            guard let config = servers[name] as? [String: Any] else { continue }
            let rawType = (config["type"] as? String) ?? (config["transport"] as? String)
            let rawURL = (config["serverUrl"] as? String)
                ?? (config["httpUrl"] as? String)
                ?? (config["url"] as? String)
            let rawCommand = config["command"] as? String
            let rawArgs = (config["args"] as? [Any])?.compactMap { $0 as? String } ?? []

            let transport = detectTransport(explicitType: rawType, url: rawURL, command: rawCommand)
            let target = summarizeTarget(transport: transport, url: rawURL, command: rawCommand, args: rawArgs)

            var isEnabled = true
            if let disabled = config["disabled"] as? Bool {
                isEnabled = !disabled
            } else if let enabled = config["enabled"] as? Bool {
                isEnabled = enabled
            }
            if disabledNames.contains(name) {
                isEnabled = false
            }

            result.append(MCPServerEntry(
                name: name,
                runtime: runtime,
                scopes: resolvedScopes,
                transport: transport,
                targetSummary: target,
                isEnabled: isEnabled,
                sourcePath: sourcePath
            ))
        }
        return result
    }

    public static func parseOpenCodeMCPConfig(
        data: Data,
        sourcePath: String,
        context: MCPInspectionContext
    ) -> [MCPServerEntry] {
        guard let raw = String(data: data, encoding: .utf8) else { return [] }
        let sanitized = Data(ChatableAgentConfigResolver.stripJSONCComments(raw).utf8)
        guard let root = try? JSONSerialization.jsonObject(with: sanitized) as? [String: Any],
              let mcp = root["mcp"] as? [String: Any] else {
            return []
        }
        // OpenCode v2 stores servers under `mcp.servers`; v1 stored them directly under `mcp`.
        let servers = (mcp["servers"] as? [String: Any]) ?? mcp
        let resolvedScopes = scopes(for: .opencode, context: context)
        var result: [MCPServerEntry] = []

        for name in servers.keys.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
            guard let config = servers[name] as? [String: Any] else { continue }
            let rawType = (config["type"] as? String)?.lowercased()
            let rawURL = config["url"] as? String
            let commandArray = (config["command"] as? [Any])?.compactMap { $0 as? String }
            let rawCommand = commandArray?.first ?? (config["command"] as? String)
            let rawArgs: [String]
            if let commandArray, commandArray.count > 1 {
                rawArgs = Array(commandArray.dropFirst())
            } else {
                rawArgs = (config["args"] as? [Any])?.compactMap { $0 as? String } ?? []
            }

            let explicitType: String?
            switch rawType {
            case "local": explicitType = "stdio"
            case "remote": explicitType = "http"
            default: explicitType = rawType
            }
            let transport = detectTransport(explicitType: explicitType, url: rawURL, command: rawCommand)
            let target = summarizeTarget(transport: transport, url: rawURL, command: rawCommand, args: rawArgs)

            var isEnabled = true
            if let disabled = config["disabled"] as? Bool {
                isEnabled = !disabled
            } else if let enabled = config["enabled"] as? Bool {
                isEnabled = enabled
            }

            result.append(MCPServerEntry(
                name: name,
                runtime: .opencode,
                scopes: resolvedScopes,
                transport: transport,
                targetSummary: target,
                isEnabled: isEnabled,
                sourcePath: sourcePath
            ))
        }
        return result
    }

    public static func parseCodexTOML(
        _ toml: String,
        sourcePath: String,
        context: MCPInspectionContext
    ) -> [MCPServerEntry] {
        struct Builder {
            var type: String?
            var url: String?
            var command: String?
            var args: [String] = []
            var enabled: Bool?
            var disabled: Bool?
        }

        var builders: [String: Builder] = [:]
        var currentServer: String?
        var ignoringSubtable = false
        var multilineArgsKeyActive = false
        var multilineArgsBuffer = ""

        func flushMultilineArgs() {
            guard multilineArgsKeyActive, let server = currentServer else { return }
            builders[server, default: Builder()].args = parseTOMLStringArray(multilineArgsBuffer)
            multilineArgsKeyActive = false
            multilineArgsBuffer = ""
        }

        for rawLine in toml.components(separatedBy: .newlines) {
            let line = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if multilineArgsKeyActive {
                multilineArgsBuffer += " " + line
                if line.contains("]") {
                    flushMultilineArgs()
                }
                continue
            }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                let header = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if let parsed = parseCodexMCPTableHeader(header) {
                    if parsed.isSubtable {
                        // Subtables such as .env, .http_headers, .env_http_headers are skipped to never read secrets.
                        currentServer = nil
                        ignoringSubtable = true
                    } else {
                        currentServer = parsed.serverName
                        ignoringSubtable = false
                        if builders[parsed.serverName] == nil {
                            builders[parsed.serverName] = Builder()
                        }
                    }
                } else {
                    currentServer = nil
                    ignoringSubtable = false
                }
                continue
            }

            guard !ignoringSubtable, let server = currentServer, let eq = line.firstIndex(of: "=") else {
                continue
            }

            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)

            switch key {
            case "command":
                builders[server, default: Builder()].command = unquoteTOMLString(value)
            case "url", "http_url", "server_url":
                builders[server, default: Builder()].url = unquoteTOMLString(value)
            case "type", "transport":
                builders[server, default: Builder()].type = unquoteTOMLString(value)
            case "enabled":
                builders[server, default: Builder()].enabled = parseTOMLBool(value)
            case "disabled":
                builders[server, default: Builder()].disabled = parseTOMLBool(value)
            case "args":
                if value.hasPrefix("[") {
                    if value.contains("]") {
                        builders[server, default: Builder()].args = parseTOMLStringArray(value)
                    } else {
                        multilineArgsKeyActive = true
                        multilineArgsBuffer = value
                    }
                }
            default:
                // Deliberately ignore env, http_headers, bearer_token_env_var, headers, etc.
                break
            }
        }
        flushMultilineArgs()

        let resolvedScopes = scopes(for: .codex, context: context)
        return builders.keys
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { name in
                let b = builders[name]!
                let transport = detectTransport(explicitType: b.type, url: b.url, command: b.command)
                let target = summarizeTarget(transport: transport, url: b.url, command: b.command, args: b.args)
                let isEnabled: Bool
                if let disabled = b.disabled {
                    isEnabled = !disabled
                } else if let enabled = b.enabled {
                    isEnabled = enabled
                } else {
                    isEnabled = true
                }
                return MCPServerEntry(
                    name: name,
                    runtime: .codex,
                    scopes: resolvedScopes,
                    transport: transport,
                    targetSummary: target,
                    isEnabled: isEnabled,
                    sourcePath: sourcePath
                )
            }
    }

    // MARK: - Target & Secret Sanitization

    /// Strips userinfo, query parameters, fragments and secret-like path segments from a URL.
    public static func sanitizeURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "—" }

        if var components = URLComponents(string: trimmed), let host = components.host, !host.isEmpty {
            components.user = nil
            components.password = nil
            components.query = nil
            components.fragment = nil
            let scheme = components.scheme ?? "https"
            let portPart = components.port.map { ":\($0)" } ?? ""
            let safePath = sanitizeURLPath(components.path)
            return "\(scheme)://\(host)\(portPart)\(safePath)"
        }

        // Fallback for non-standard URLs: drop userinfo, query, fragment.
        var fallback = trimmed
        if let q = fallback.firstIndex(of: "?") { fallback = String(fallback[..<q]) }
        if let f = fallback.firstIndex(of: "#") { fallback = String(fallback[..<f]) }
        if let schemeRange = fallback.range(of: "://"),
           let at = fallback[schemeRange.upperBound...].firstIndex(of: "@") {
            fallback = String(fallback[..<schemeRange.upperBound]) + String(fallback[fallback.index(after: at)...])
        }
        return fallback.isEmpty ? "—" : fallback
    }

    /// Summarizes a stdio command without exposing secret arguments, tokens or credentials.
    public static func sanitizeCommand(_ command: String, args: [String]) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "—" }
        let binary = URL(fileURLWithPath: trimmed).lastPathComponent
        let baseName = binary.isEmpty ? trimmed : binary

        guard launcherCommands.contains(baseName.lowercased()) else {
            return baseName
        }

        // For generic launchers (npx, uvx, node, python3…), surface the first safe package/script token.
        var skipNextValue = false
        for arg in args {
            let token = arg.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty { continue }
            if skipNextValue {
                skipNextValue = false
                continue
            }
            if token.hasPrefix("-") {
                // Flags that take a following value (e.g. --token <val>, -e KEY=VAL, --env ...)
                if !token.contains("=") && takesFollowingValue(flag: token) {
                    skipNextValue = true
                }
                continue
            }
            if looksSensitive(token) { continue }
            if token.hasPrefix("http://") || token.hasPrefix("https://") {
                return "\(baseName) \(sanitizeURL(token))"
            }
            let displayArg = token.contains("/") && !token.hasPrefix("@")
                ? URL(fileURLWithPath: token).lastPathComponent
                : token
            if displayArg.isEmpty || looksSensitive(displayArg) { continue }
            return "\(baseName) \(displayArg)"
        }
        return baseName
    }

    // MARK: - Helpers

    private static func displayPath(relative: String) -> String {
        "~/" + relative
    }

    private static func parseClaudeDisabledServerNames(data: Data?) -> Set<String> {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["disabledMcpjsonServers"] as? [String] else {
            return []
        }
        return Set(list)
    }

    private static func detectTransport(explicitType: String?, url: String?, command: String?) -> MCPTransport {
        if let explicit = explicitType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !explicit.isEmpty {
            if explicit == "sse" { return .sse }
            if explicit.contains("http") { return .http }
            if explicit == "stdio" { return .stdio }
        }
        if let url = url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            let lower = url.lowercased()
            if lower.contains("/sse") || lower.hasSuffix("sse") { return .sse }
            return .http
        }
        if let command = command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty {
            return .stdio
        }
        return .stdio
    }

    private static func summarizeTarget(transport: MCPTransport, url: String?, command: String?, args: [String]) -> String {
        switch transport {
        case .http, .sse:
            if let url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return sanitizeURL(url)
            }
            if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return sanitizeCommand(command, args: args)
            }
            return "—"
        case .stdio:
            if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return sanitizeCommand(command, args: args)
            }
            if let url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return sanitizeURL(url)
            }
            return "—"
        }
    }

    private static func sanitizeURLPath(_ path: String) -> String {
        guard !path.isEmpty, path != "/" else { return "" }
        let segments = path.split(separator: "/", omittingEmptySubsequences: true)
        let safeSegments = segments.map { segment -> String in
            let s = String(segment)
            if looksLikePathSecret(s) { return "…" }
            return s
        }
        return "/" + safeSegments.joined(separator: "/")
    }

    private static func looksLikePathSecret(_ segment: String) -> Bool {
        let lower = segment.lowercased()
        if secretPrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        // Long opaque token-like segment (e.g. >= 32 hex/base64url chars without spaces)
        if segment.count >= 32,
           segment.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
           segment.contains(where: \.isNumber),
           segment.contains(where: \.isLetter) {
            return true
        }
        return false
    }

    private static func takesFollowingValue(flag: String) -> Bool {
        let lower = flag.lowercased()
        if lower == "-e" || lower == "--env" || lower == "-h" || lower == "--header" || lower == "--from" || lower == "-p" || lower == "--package" {
            return true
        }
        return sensitiveKeywords.contains(where: { lower.contains($0) })
    }

    private static func looksSensitive(_ token: String) -> Bool {
        let lower = token.lowercased()
        if secretPrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        if let eq = lower.firstIndex(of: "=") {
            let key = String(lower[..<eq])
            if sensitiveKeywords.contains(where: { key.contains($0) }) { return true }
        }
        return false
    }

    // MARK: - Minimal TOML Helpers

    private static func parseCodexMCPTableHeader(_ header: String) -> (serverName: String, isSubtable: Bool)? {
        guard header.hasPrefix("mcp_servers.") else { return nil }
        let remainder = String(header.dropFirst("mcp_servers.".count))
        guard !remainder.isEmpty else { return nil }

        // Split into TOML key segments respecting quoted keys like "my.server".env
        var segments: [String] = []
        var current = ""
        var quote: Character?
        for ch in remainder {
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "." {
                segments.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        segments.append(current.trimmingCharacters(in: .whitespaces))
        let cleaned = segments.filter { !$0.isEmpty }
        guard let name = cleaned.first else { return nil }
        return (name, cleaned.count > 1)
    }

    private static func stripTOMLComment(_ line: String) -> String {
        var result = ""
        var quote: Character?
        var escaped = false
        for ch in line {
            if let q = quote {
                result.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" && q == "\"" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                }
            } else {
                if ch == "#" { break }
                if ch == "\"" || ch == "'" { quote = ch }
                result.append(ch)
            }
        }
        return result
    }

    private static func unquoteTOMLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")),
           trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func parseTOMLBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    private static func parseTOMLStringArray(_ raw: String) -> [String] {
        guard let open = raw.firstIndex(of: "["), let close = raw.lastIndex(of: "]"), open < close else {
            return []
        }
        let body = raw[raw.index(after: open)..<close]
        var items: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for ch in body {
            if let q = quote {
                if escaped {
                    current.append(ch)
                    escaped = false
                } else if ch == "\\" && q == "\"" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "," {
                let token = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !token.isEmpty { items.append(token) }
                current = ""
            } else if !ch.isWhitespace {
                current.append(ch)
            }
        }
        let last = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { items.append(last) }
        return items
    }
}
