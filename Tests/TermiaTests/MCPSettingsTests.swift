import AppKit
import XCTest
@testable import Termia

final class MCPSettingsTests: XCTestCase {
    private func makeTempHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermiaMCPTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ content: String, to root: URL, relativePath: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    func testParsesAGYClaudeAndCodexConfigs() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        try write("""
        {
          "mcpServers": {
            "blender": {
              "command": "/Users/jeremy/.local/bin/mcp-for-blender",
              "args": ["--port", "9876"]
            },
            "remote_docs": {
              "type": "sse",
              "serverUrl": "https://docs.example.com/v1/sse"
            },
            "paused_tool": {
              "command": "npx",
              "args": ["-y", "@modelcontextprotocol/server-memory"],
              "disabled": true
            }
          }
        }
        """, to: home, relativePath: ".gemini/antigravity/mcp_config.json")

        try write("""
        {
          "mcpServers": {
            "linear": {
              "type": "http",
              "url": "https://mcp.linear.app/mcp"
            },
            "legacy_off": {
              "command": "uvx",
              "args": ["mcp-server-git"]
            }
          }
        }
        """, to: home, relativePath: ".claude.json")

        try write("""
        {
          "disabledMcpjsonServers": ["legacy_off"]
        }
        """, to: home, relativePath: ".claude/settings.json")

        try write("""
        model = "gpt-6.2-sol"

        [mcp_servers.node_repl]
        command = "npx"
        args = [
          "-y",
          "@modelcontextprotocol/server-filesystem",
          "/tmp/work"
        ]

        [mcp_servers."design.api"]
        url = "https://mcp.figma.com/mcp"
        enabled = false
        """, to: home, relativePath: ".codex/config.toml")

        let context = MCPInspectionContext(ctoRuntime: .agy, workersMode: .automatic([.agy, .claude, .codex]))
        let snapshot = MCPServerInspector.inspect(home: home, context: context)

        XCTAssertEqual(snapshot.servers.count, 7)

        let blender = try XCTUnwrap(snapshot.servers.first { $0.runtime == .agy && $0.name == "blender" })
        XCTAssertEqual(blender.transport, .stdio)
        XCTAssertEqual(blender.targetSummary, "mcp-for-blender")
        XCTAssertTrue(blender.isEnabled)
        XCTAssertEqual(blender.sourcePath, "~/.gemini/antigravity/mcp_config.json")

        let remoteDocs = try XCTUnwrap(snapshot.servers.first { $0.runtime == .agy && $0.name == "remote_docs" })
        XCTAssertEqual(remoteDocs.transport, .sse)
        XCTAssertEqual(remoteDocs.targetSummary, "https://docs.example.com/v1/sse")
        XCTAssertTrue(remoteDocs.isEnabled)

        let paused = try XCTUnwrap(snapshot.servers.first { $0.runtime == .agy && $0.name == "paused_tool" })
        XCTAssertEqual(paused.targetSummary, "npx @modelcontextprotocol/server-memory")
        XCTAssertFalse(paused.isEnabled)

        let linear = try XCTUnwrap(snapshot.servers.first { $0.runtime == .claude && $0.name == "linear" })
        XCTAssertEqual(linear.transport, .http)
        XCTAssertEqual(linear.targetSummary, "https://mcp.linear.app/mcp")
        XCTAssertTrue(linear.isEnabled)
        XCTAssertEqual(linear.sourcePath, "~/.claude.json")

        let legacyOff = try XCTUnwrap(snapshot.servers.first { $0.runtime == .claude && $0.name == "legacy_off" })
        XCTAssertEqual(legacyOff.targetSummary, "uvx mcp-server-git")
        XCTAssertFalse(legacyOff.isEnabled)

        let nodeRepl = try XCTUnwrap(snapshot.servers.first { $0.runtime == .codex && $0.name == "node_repl" })
        XCTAssertEqual(nodeRepl.transport, .stdio)
        XCTAssertEqual(nodeRepl.targetSummary, "npx @modelcontextprotocol/server-filesystem")
        XCTAssertTrue(nodeRepl.isEnabled)
        XCTAssertEqual(nodeRepl.sourcePath, "~/.codex/config.toml")

        let designAPI = try XCTUnwrap(snapshot.servers.first { $0.runtime == .codex && $0.name == "design.api" })
        XCTAssertEqual(designAPI.transport, .http)
        XCTAssertEqual(designAPI.targetSummary, "https://mcp.figma.com/mcp")
        XCTAssertFalse(designAPI.isEnabled)
    }

    func testSeparatesCTOAndWorkersAccordingToActiveConfig() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        try write(#"{"mcpServers":{"agy_only":{"command":"mcp-agy"}}}"#, to: home, relativePath: ".gemini/config/mcp_config.json")
        try write(#"{"mcpServers":{"claude_only":{"command":"mcp-claude"}}}"#, to: home, relativePath: ".claude.json")
        try write("""
        [mcp_servers.codex_only]
        command = "mcp-codex"
        """, to: home, relativePath: ".codex/config.toml")

        // CTO = AGY, Workers = fixed Claude
        let fixedSettings = CTOWorkerSettings(agent: .claude, isDynamic: false)
        let fixedContext = MCPInspectionContext(ctoRuntime: .agy, workerSettings: fixedSettings)
        let fixedSnapshot = MCPServerInspector.inspect(home: home, context: fixedContext)

        XCTAssertEqual(fixedSnapshot.ctoServers.map(\.name), ["agy_only"])
        XCTAssertEqual(fixedSnapshot.workerServers.map(\.name), ["claude_only"])
        let codexEntry = try XCTUnwrap(fixedSnapshot.servers.first { $0.name == "codex_only" })
        XCTAssertTrue(codexEntry.scopes.isEmpty)

        // CTO = Claude, Workers = dynamic grid with Claude + Codex
        var dynamicSettings = CTOWorkerSettings(agent: .claude, isDynamic: true)
        dynamicSettings.setProfile(agent: .codex, model: "gpt-6.3-astra", effort: "high", for: .complex, orchestrator: .claude, snapshots: [:])
        let dynamicContext = MCPInspectionContext(ctoRuntime: .claude, workerSettings: dynamicSettings)
        let dynamicSnapshot = MCPServerInspector.inspect(home: home, context: dynamicContext)

        XCTAssertEqual(dynamicSnapshot.ctoServers.map(\.name), ["claude_only"])
        XCTAssertEqual(Set(dynamicSnapshot.workerServers.map(\.name)), ["claude_only", "codex_only"])
        XCTAssertEqual(dynamicSnapshot.servers.first { $0.name == "claude_only" }?.scopes, [.cto, .workers])
        XCTAssertEqual(dynamicSnapshot.servers.first { $0.name == "codex_only" }?.scopes, [.workers])
        XCTAssertEqual(dynamicSnapshot.servers.first { $0.name == "agy_only" }?.scopes, [])
    }

    func testMasksSecretsInEnvHeadersURLsAndArguments() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let secretA = "sk-live-SUPERSECRETVALUE999"
        let secretB = "ghp_TOPSECRETGITHUBTOKEN123456"
        let secretC = "bearer_secret_header_value_777"
        let secretD = "my_query_api_key_888"
        let secretE = "db_password_444"

        try write("""
        {
          "mcpServers": {
            "secure_http": {
              "type": "http",
              "url": "https://admin:\(secretE)@api.service.example/mcp/\(secretB)?api_key=\(secretD)#frag",
              "headers": {
                "Authorization": "Bearer \(secretC)",
                "X-Api-Key": "\(secretA)"
              }
            },
            "secure_stdio": {
              "command": "npx",
              "args": ["--api-key", "\(secretA)", "API_TOKEN=\(secretB)", "-y", "@example/mcp-server"],
              "env": {
                "OPENAI_API_KEY": "\(secretA)",
                "GITHUB_TOKEN": "\(secretB)"
              }
            }
          }
        }
        """, to: home, relativePath: ".gemini/antigravity/mcp_config.json")

        try write("""
        [mcp_servers.codex_secret]
        command = "node"
        args = ["--token", "\(secretA)", "/opt/tools/server.js"]

        [mcp_servers.codex_secret.env]
        SECRET_KEY = "\(secretB)"

        [mcp_servers.codex_secret.http_headers]
        Authorization = "Bearer \(secretC)"
        """, to: home, relativePath: ".codex/config.toml")

        let snapshot = MCPServerInspector.inspect(
            home: home,
            context: MCPInspectionContext(ctoRuntime: .agy, workersMode: .automatic([.agy, .claude, .codex]))
        )

        // Subtables (.env, .http_headers) must not be treated as separate servers.
        XCTAssertEqual(snapshot.servers.count, 3)

        let serialized = snapshot.servers.map {
            "\($0.name)|\($0.targetSummary)|\($0.sourcePath)"
        }.joined(separator: "\n")

        for secret in [secretA, secretB, secretC, secretD, secretE] {
            XCTAssertFalse(serialized.contains(secret), "Secret leaked into MCPServerEntry: \(secret)")
        }

        let secureHTTP = try XCTUnwrap(snapshot.servers.first { $0.name == "secure_http" })
        XCTAssertEqual(secureHTTP.targetSummary, "https://api.service.example/mcp/…")

        let secureStdio = try XCTUnwrap(snapshot.servers.first { $0.name == "secure_stdio" })
        XCTAssertEqual(secureStdio.targetSummary, "npx @example/mcp-server")

        let codexSecret = try XCTUnwrap(snapshot.servers.first { $0.name == "codex_secret" })
        XCTAssertEqual(codexSecret.targetSummary, "node server.js")
    }

    func testEmptyHomeProducesEmptySnapshotAndCleanEmptyStateView() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let context = MCPInspectionContext(ctoRuntime: .agy, workerSettings: CTOWorkerSettings(agent: .claude))
        let snapshot = MCPServerInspector.inspect(home: home, context: context)
        XCTAssertTrue(snapshot.servers.isEmpty)
        XCTAssertTrue(snapshot.ctoServers.isEmpty)
        XCTAssertTrue(snapshot.workerServers.isEmpty)

        _ = NSApplication.shared
        let view = MCPSettingsView()
        var refreshCount = 0
        view.readContext = { context }
        view.inspect = { ctx in
            refreshCount += 1
            return MCPServerInspector.inspect(home: home, context: ctx)
        }
        view.refresh()
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(view.snapshot, snapshot)

        view.refreshButton.performClick(nil)
        XCTAssertEqual(refreshCount, 2)
    }
}
