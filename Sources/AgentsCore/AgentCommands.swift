import AppUI
import Darwin
import Foundation

public enum AgentCommands {
    public static func resumeArguments(thread: UUID, directory: String, shell: String, command: String? = nil) -> [String] {
        resumeArguments(conversation: SavedAgentConversation(agent: .codex, id: thread),
                        directory: directory, shell: shell, command: command)
    }

    public static func resumeArguments(conversation: SavedAgentConversation, directory: String, shell: String, command: String? = nil) -> [String] {
        let identifier = conversation.id.uuidString.lowercased()
        let resumeCommand: [String]
        let clearApps: [String]
        switch conversation.agent {
        case .codex:
            let executable = command ?? bundledExecutable(["mimpli-codex", "termia-codex"]) ?? "codex"
            resumeCommand = [executable, "resume", identifier, "--cd", directory]
            clearApps = ["codex"]
        case .claude:
            let executable = command ?? bundledExecutable(["mimpli-claude", "termia-claude"]) ?? "claude"
            resumeCommand = [executable, "--resume", identifier]
            clearApps = ["claude", "claude-code"]
        case .agy:
            let executable = command ?? bundledExecutable(["mimpli-agy", "termia-agy"]) ?? "agy"
            resumeCommand = [executable, "--resume", identifier]
            clearApps = ["antigravity"]
        case .opencode:
            let executable = command ?? bundledExecutable(["mimpli-opencode", "termia-opencode"]) ?? "opencode"
            resumeCommand = [executable, "--session", identifier]
            clearApps = ["opencode"]
        case .pi:
            let executable = command ?? bundledExecutable(["mimpli-pi", "termia-pi"]) ?? "pi"
            resumeCommand = [executable, "--session", identifier]
            clearApps = ["pi"]
        }
        // Start after the user's interactive startup files. Clear status and leave a normal login shell on exit.
        let clearLines = clearApps.map { "printf '\\033]7501;state=clear:app=\($0)\\007'" }.joined(separator: "\n")
        let shellEnv = shellEnvironment(shell: shell)
        let execLine: String
        if !shellEnv.isEmpty {
            let assignments = shellEnv.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            execLine = "exec " + ShellQuote.command(["/usr/bin/env"] + assignments + [shell, "-l"])
        } else {
            execLine = "exec " + ShellQuote.command([shell, "-l"])
        }
        let script = [ShellQuote.command(resumeCommand), clearLines, execLine].joined(separator: "\n")
        return ["-l", "-i", "-c", script]
    }

    private static func bundledExecutable(_ names: [String]) -> String? {
        guard let commands = Bundle.main.resourceURL?.appendingPathComponent("AgentCommands") else { return nil }
        for name in names {
            let path = commands.appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    public static func shellEnvironment(shell: String) -> [String: String] {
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

    public static func configureShellPath() {
        guard let commands = Bundle.main.resourceURL?.appendingPathComponent("AgentCommands"),
              !commands.path.contains(":"),
              ["mimpli-claude", "mimpli-codex", "mimpli-agy", "mimpli-opencode", "mimpli-pi"].contains(where: {
                  FileManager.default.isExecutableFile(atPath: commands.appendingPathComponent($0).path)
              }) else { return }

        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        setenv("PATH", "\(commands.path):\(path)", 1)
    }
}
