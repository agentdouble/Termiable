import Foundation
import Darwin
import AgentBrowserCore
import MimpliControlCore

let args = Array(CommandLine.arguments.dropFirst())
do {
    if args.count == 3, args[0] == "mcp", args[1] == "--config" {
        BrowserMCP.run(configuration: args[2])
    } else if args.count >= 5, args[0] == "agent", args[3] == "--" {
        let provider = args[1], config = args[2], executable = args[4]
        var forwarded = Array(args.dropFirst(5))
        if (try? BrowserAccess.read(config)) != nil {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let codex = (try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"))) ?? ""
            let claudeData = try? Data(contentsOf: home.appendingPathComponent(".claude.json"))
            let claude = claudeData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["mcpServers"] as? [String: Any] ?? [:]
            forwarded = try BrowserAgentLaunch.arguments(provider: provider, helper: URL(fileURLWithPath: CommandLine.arguments[0]).standardized.path,
                                                         configuration: config, original: forwarded, codexConfig: codex, claudeConfig: claude)
        }
        if provider == "codex", let control = ProcessInfo.processInfo.environment["MIMPLI_CONTROL_CONFIG"],
           FileManager.default.fileExists(atPath: control) {
            let helper = URL(fileURLWithPath: CommandLine.arguments[0]).standardized.deletingLastPathComponent().appendingPathComponent("MimpliControl")
            guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw ControlFailure("Mimpli control helper is missing. Rebuild Mimpli.") }
            forwarded = try ControlAgentLaunch.codexArguments(helper: helper.path, configuration: control, original: forwarded)
        }
        let allocated = ([executable] + forwarded).map { strdup($0) }
        var argv = allocated + [nil]
        argv.withUnsafeMutableBufferPointer { _ = execv(executable, $0.baseAddress!) }
        allocated.forEach { free($0) }
        throw BrowserFailure("Could not start \(provider).")
    } else {
        throw BrowserFailure("Usage: MimpliBrowser mcp --config <session.json>")
    }
} catch {
    fputs(error.localizedDescription + "\n", stderr)
    exit(1)
}
