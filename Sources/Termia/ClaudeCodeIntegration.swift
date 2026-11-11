import Foundation
import Darwin

enum ClaudeCodeIntegration {
    static func configureShellPath() {
        guard let commands = Bundle.main.resourceURL?.appendingPathComponent("AgentCommands"),
              !commands.path.contains(":"),
              FileManager.default.isExecutableFile(atPath: commands.appendingPathComponent("termia-claude").path) else {
            return
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        setenv("PATH", "\(commands.path):\(path)", 1)
    }

    static func conversation(in terminalTitle: String) -> String? {
        guard terminalTitle.hasPrefix("✳ ") else { return nil }
        let name = terminalTitle.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "Claude Code", name != "Claude" else { return nil }
        return name
    }
}
