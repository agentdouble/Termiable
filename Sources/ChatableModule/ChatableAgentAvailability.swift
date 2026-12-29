import AgentsCore
import AppUI
import Foundation
import RemoteSSH

/// Tells which agents cannot run: not installed, or signed out. In doubt, an agent is considered usable.
enum ChatableAgentAvailability {
    /// Sign-in state as each CLI reports it, without starting a sign-in.
    private static let statusCommands: [SessionAgent: [String]] = [
        .claude: ["auth", "status"],
        .codex: ["login", "status"],
        .agy: ["models"],
        .opencode: ["models"],
        .pi: ["--list-models", "--offline"],
    ]

    static func unavailableAgents(connection: SSHConnection?) -> Set<SessionAgent> {
        connection.map(remote) ?? local()
    }

    private static func local() -> Set<SessionAgent> {
        let environment = ChatableCLIClient.enrichedEnvironment(from: ProcessInfo.processInfo.environment)
        return Set(CTOWorkerSettings.selectableAgents.filter { agent in
            guard let executable = UsageCommand.executable(named: agent.rawValue) else { return true }
            guard let result = try? SubprocessRunner.run(
                executableURL: executable, arguments: statusCommands[agent] ?? [], environment: environment, timeout: 6
            ) else { return false }
            return saysSignedOut(agent, output: String(decoding: result.stdout + result.stderr, as: UTF8.self), status: result.terminationStatus)
        })
    }

    private static func remote(_ connection: SSHConnection) -> Set<SessionAgent> {
        let commands = Dictionary(uniqueKeysWithValues: statusCommands.map { ($0.key.rawValue, $0.value) })
        if RemoteExecution.isWindows(connection, detectIfNeeded: true) {
            guard let output = try? RemoteExecution.runRaw(
                connection,
                command: WindowsRemoteAgentSupport.agentAvailabilityCommand(statusCommands: commands),
                timeout: 25
            ) else { return [] }
            return parseRemote(output)
        }
        let script = """
        import json, shutil, subprocess, sys
        out = {}
        for agent, args in json.loads(sys.argv[1]).items():
            exe = shutil.which(agent)
            if not exe:
                out[agent] = None
                continue
            try:
                run = subprocess.run([exe] + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=6)
                out[agent] = [run.returncode, run.stdout.decode("utf-8", "replace")[:4000]]
            except Exception:
                out[agent] = [0, ""]
        print(json.dumps(out))
        """
        guard let argument = try? JSONSerialization.data(withJSONObject: commands),
              let output = try? RemoteExecution.run(
                  connection, command: ShellQuote.command(["python3", "-c", script, String(decoding: argument, as: UTF8.self)]), timeout: 25
              ) else { return [] }
        return parseRemote(output)
    }

    static func parseRemote(_ output: Data) -> Set<SessionAgent> {
        guard let json = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else { return [] }
        return Set(CTOWorkerSettings.selectableAgents.filter { agent in
            guard let entry = json[agent.rawValue] else { return false }
            guard let entry = entry as? [Any], entry.count == 2 else { return true }
            return saysSignedOut(agent, output: entry[1] as? String ?? "", status: Int32(entry[0] as? Int ?? 0))
        })
    }

    static func saysSignedOut(_ agent: SessionAgent, output: String, status: Int32) -> Bool {
        switch agent {
        case .claude:
            return output.range(of: #""loggedIn"\s*:\s*false"#, options: .regularExpression) != nil
        case .codex:
            return output.localizedCaseInsensitiveContains("not logged in")
        case .agy:
            return status != 0 && output.range(of: "log ?in|sign ?in|logged out|unauthenticated", options: [.regularExpression, .caseInsensitive]) != nil
        case .opencode:
            return status != 0 && output.range(of: "log ?in|sign ?in|logged out|unauthenticated|no providers", options: [.regularExpression, .caseInsensitive]) != nil
        case .pi:
            return output.localizedCaseInsensitiveContains("no models available")
                || (status != 0 && output.range(of: "log ?in|sign ?in|no models|unauthenticated|api key", options: [.regularExpression, .caseInsensitive]) != nil)
        }
    }
}
