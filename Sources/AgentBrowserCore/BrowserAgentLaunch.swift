import Foundation

public enum BrowserAgentLaunch {
    /// Per-invocation overrides leave accounts, global config and other MCPs intact.
    public static func arguments(provider: String, helper: String, configuration: String, original: [String], codexConfig: String = "", claudeConfig: [String: Any] = [:]) throws -> [String] {
        let args = ["mcp", "--config", configuration]
        if provider == "codex" {
            var overrides = ["-c", "mcp_servers.termish_browser.command=\(try BrowserJSON.string(helper))",
                             "-c", "mcp_servers.termish_browser.args=\(try BrowserJSON.string(args))",
                             "-c", "mcp_servers.termish_browser.enabled=true"]
            // Known browser MCPs use a separate Chrome by default. Disable their
            // tools for this invocation so the agent chooses its scoped connection.
            for name in ["devtools", "chrome-devtools", "playwright"] {
                if codexConfig.contains("[mcp_servers.\(name)]") || codexConfig.contains("[mcp_servers.\"\(name)\"]") {
                    overrides += ["-c", "mcp_servers.\(name).enabled=false"]
                }
            }
            return overrides + original
        }
        let transport: [String: Any] = ["type": "stdio", "command": helper, "args": args]
        var servers: [String: Any] = ["termish_browser": transport]
        for (name, value) in claudeConfig {
            guard let server = value as? [String: Any], let existing = server["args"] as? [String],
                  existing.contains(where: { $0.contains("chrome-devtools-mcp") || $0.contains("@playwright/mcp") }) else { continue }
            servers[name] = transport
        }
        return ["--mcp-config", try BrowserJSON.string(["mcpServers": servers]), "--no-chrome"] + original
    }
}
