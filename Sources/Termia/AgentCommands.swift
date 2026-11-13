import Darwin
import Foundation

enum AgentCommands {
    static func resumeArguments(thread: UUID, directory: String, shell: String, command: String? = nil) -> [String] {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("AgentCommands/termia-codex").path
        let executable = command ?? bundled.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "codex"
        // Start after the user's interactive startup files. A normal login shell remains on exit.
        let script = ShellQuote.command([executable, "resume", thread.uuidString.lowercased(), "--cd", directory])
            + "\nexec " + ShellQuote.command([shell, "-l"])
        return ["-l", "-i", "-c", script]
    }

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
              ["mimpli-claude", "mimpli-codex"].contains(where: {
                  FileManager.default.isExecutableFile(atPath: commands.appendingPathComponent($0).path)
              }) else { return }

        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        setenv("PATH", "\(commands.path):\(path)", 1)
    }
}
