import Darwin
import Foundation

enum AgentCommands {
    static func shellEnvironment(shell: String) -> [String: String] {
        guard URL(fileURLWithPath: shell).lastPathComponent == "zsh",
              let resources = Bundle.main.resourceURL else { return [:] }
        let integration = resources.appendingPathComponent("ShellIntegration")
        guard FileManager.default.fileExists(atPath: integration.appendingPathComponent(".zshenv").path) else { return [:] }
        let original = ProcessInfo.processInfo.environment["ZDOTDIR"]
        return ["ZDOTDIR": integration.path,
                "TERMISH_ORIGINAL_ZDOTDIR": original ?? "",
                "TERMISH_ORIGINAL_ZDOTDIR_SET": original == nil ? "0" : "1",
                "TERMISH_AGENT_COMMANDS": resources.appendingPathComponent("AgentCommands").path]
    }

    static func configureShellPath() {
        guard let commands = Bundle.main.resourceURL?.appendingPathComponent("AgentCommands"),
              !commands.path.contains(":"),
              ["termia-claude", "termia-codex"].contains(where: {
                  FileManager.default.isExecutableFile(atPath: commands.appendingPathComponent($0).path)
              }) else { return }

        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        setenv("PATH", "\(commands.path):\(path)", 1)
    }
}
