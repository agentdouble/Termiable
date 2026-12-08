import Foundation

public enum BrowserAgentLaunch {
    private static let agySubcommands: Set<String> = [
        "acp", "agent", "agents", "changelog", "conversations", "help",
        "install", "mcp", "mic-serve", "models", "plugin", "plugins",
        "remote-control", "update", "usage",
    ]

    private static let piSubcommands: Set<String> = [
        "auth", "config", "help", "install", "list", "mcp",
        "remove", "uninstall", "update",
    ]

    /// Per-invocation overrides leave accounts, global config and other MCPs intact.
    public static func arguments(
        provider: String,
        helper: String,
        configuration: String,
        original: [String],
        codexConfig: String = "",
        claudeConfig: [String: Any] = [:],
        agyConfig: [String: Any] = [:]
    ) throws -> [String] {
        let args = ["mcp", "--config", configuration]
        if provider == "codex" {
            var overrides = ["-c", "mcp_servers.mimpli_browser.command=\(try BrowserJSON.string(helper))",
                             "-c", "mcp_servers.mimpli_browser.args=\(try BrowserJSON.string(args))",
                             "-c", "mcp_servers.mimpli_browser.enabled=true"]
            // Known browser MCPs use a separate Chrome by default. Disable their
            // tools for this invocation so the agent chooses its scoped connection.
            for name in ["devtools", "chrome-devtools", "playwright"] {
                if codexConfig.contains("[mcp_servers.\(name)]") || codexConfig.contains("[mcp_servers.\"\(name)\"]") {
                    overrides += ["-c", "mcp_servers.\(name).enabled=false"]
                }
            }
            return overrides + original
        }
        if provider == "agy" {
            if let first = original.first, agySubcommands.contains(first) {
                return original
            }
            if original.contains("--help") || original.contains("-h") || original.contains("--version") {
                return original
            }
            let workspaceDir = try writeAgyWorkspaceConfig(
                helper: helper,
                configuration: configuration,
                args: args,
                agyConfig: agyConfig
            )
            return ["--add-dir", workspaceDir.path] + original
        }
        if provider == "pi" {
            if let first = original.first, piSubcommands.contains(first) {
                return original
            }
            if original.contains("--help") || original.contains("-h") || original.contains("--version")
                || original.contains("--list-models") || original.contains("--no-mcp") {
                return original
            }
            let extensionFile = try writePiExtension(
                helper: helper,
                configuration: configuration,
                args: args
            )
            return ["-e", extensionFile.path] + original
        }
        let transport: [String: Any] = ["type": "stdio", "command": helper, "args": args]
        var servers: [String: Any] = ["mimpli_browser": transport]
        for (name, value) in claudeConfig {
            guard let server = value as? [String: Any], let existing = server["args"] as? [String],
                  existing.contains(where: { $0.contains("chrome-devtools-mcp") || $0.contains("@playwright/mcp") }) else { continue }
            servers[name] = transport
        }
        return ["--mcp-config", try BrowserJSON.string(["mcpServers": servers]), "--no-chrome"] + original
    }

    public static func agyWorkspaceDirectory(for configuration: String) -> URL {
        let configURL = URL(fileURLWithPath: configuration).standardized
        let stem = configURL.deletingPathExtension().lastPathComponent
        let parent = configURL.deletingLastPathComponent()
        if parent.lastPathComponent == "Sessions" {
            return parent.deletingLastPathComponent()
                .appendingPathComponent("Agy", isDirectory: true)
                .appendingPathComponent(stem, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-agy-browser-\(getuid())", isDirectory: true)
            .appendingPathComponent(stem, isDirectory: true)
    }

    public static func piExtensionFile(for configuration: String) -> URL {
        let configURL = URL(fileURLWithPath: configuration).standardized
        let stem = configURL.deletingPathExtension().lastPathComponent
        let parent = configURL.deletingLastPathComponent()
        if parent.lastPathComponent == "Sessions" {
            return parent.deletingLastPathComponent()
                .appendingPathComponent("Pi", isDirectory: true)
                .appendingPathComponent("\(stem).mjs")
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-pi-browser-\(getuid())", isDirectory: true)
            .appendingPathComponent("\(stem).mjs")
    }

    private static func writePiExtension(
        helper: String,
        configuration: String,
        args: [String]
    ) throws -> URL {
        let fm = FileManager.default
        let extensionFile = piExtensionFile(for: configuration)
        let piDir = extensionFile.deletingLastPathComponent()
        try fm.createDirectory(at: piDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: piDir.path)

        let configObject: [String: Any] = [
            "command": helper,
            "args": args,
            "exposure": "direct",
            "description": "Control Termiable's integrated browser for this terminal session.",
        ]
        let configJSON = try BrowserJSON.string(configObject)
        let source = """
        export default function (pi) {
          pi.registerMcpServer("mimpli_browser", \(configJSON));
        }
        """
        try Data(source.utf8).write(to: extensionFile, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: extensionFile.path)
        return extensionFile
    }

    private static func writeAgyWorkspaceConfig(
        helper: String,
        configuration: String,
        args: [String],
        agyConfig: [String: Any]
    ) throws -> URL {
        let fm = FileManager.default
        let workspaceDir = agyWorkspaceDirectory(for: configuration)
        let agyRoot = workspaceDir.deletingLastPathComponent()
        let agentsDir = workspaceDir.appendingPathComponent(".agents", isDirectory: true)
        try fm.createDirectory(at: agentsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agyRoot.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspaceDir.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agentsDir.path)

        var servers: [String: Any] = [
            "mimpli_browser": [
                "command": helper,
                "args": args,
            ] as [String: Any],
        ]
        for (name, value) in agyConfig {
            guard name != "mimpli_browser",
                  let server = value as? [String: Any],
                  let existing = server["args"] as? [String],
                  existing.contains(where: { $0.contains("chrome-devtools-mcp") || $0.contains("@playwright/mcp") }) else {
                continue
            }
            servers[name] = [
                "command": helper,
                "args": args,
                "disabled": true,
            ] as [String: Any]
        }
        let data = try BrowserJSON.encode(["mcpServers": servers])
        let configFile = agentsDir.appendingPathComponent("mcp_config.json")
        try data.write(to: configFile, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFile.path)
        return workspaceDir
    }
}
