import Darwin
import Foundation

enum AgentCommands {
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
