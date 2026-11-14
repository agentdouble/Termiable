import Foundation
import Darwin
import MimpliControlCore
import AgentSkills

var args = Array(CommandLine.arguments.dropFirst())
do {
    var configuration = ProcessInfo.processInfo.environment["MIMPLI_CONTROL_CONFIG"] ?? ControlAccess.configuration(dev: false).path
    if let flag = args.first {
        if flag == "--dev" || flag == "--prod" { configuration = ControlAccess.configuration(dev: flag == "--dev").path; args.removeFirst() }
        else if flag == "--config", args.count >= 2 { configuration = args[1]; args.removeFirst(2) }
    }
    switch args.first {
    case "mcp" where args.count == 1: ControlMCP.run(configuration: configuration)
    case "skills" where args.count == 1:
        let bundled = URL(fileURLWithPath: CommandLine.arguments[0]).standardized.deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Skills")
        let result = SkillInstaller().status(bundledAt: bundled)
        print(try ControlJSON.string(["skills": JSONSerialization.jsonObject(with: JSONEncoder().encode(result))]))
    case "--help", "help":
        guard args.count == 1 else { throw ControlFailure(ControlCLI.usage) }
        print(ControlCLI.usage)
    default:
        print(try ControlJSON.string(ControlCLI.evaluate(args) { tool, arguments in
            try ControlClient.call(configuration: configuration, tool: tool, arguments: arguments)
        }))
    }
} catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
