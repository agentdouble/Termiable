import Foundation
import Darwin
import MimpliControlCore

var args = Array(CommandLine.arguments.dropFirst())
do {
    var configuration = ProcessInfo.processInfo.environment["MIMPLI_CONTROL_CONFIG"] ?? ControlAccess.configuration(dev: false).path
    if let flag = args.first {
        if flag == "--dev" || flag == "--prod" { configuration = ControlAccess.configuration(dev: flag == "--dev").path; args.removeFirst() }
        else if flag == "--config", args.count >= 2 { configuration = args[1]; args.removeFirst(2) }
    }
    switch args.first {
    case "mcp" where args.count == 1: ControlMCP.run(configuration: configuration)
    case "tools" where args.count == 1: print(try ControlJSON.string(["tools": ControlTools.definitions]))
    case "state" where args.count == 1: print(try ControlJSON.string(ControlClient.call(configuration: configuration, tool: "mimpli_state", arguments: [:])))
    case "call" where (2...3).contains(args.count):
        let arguments = args.count == 3 ? try ControlJSON.object(Data(args[2].utf8)) : [:]
        print(try ControlJSON.string(ControlClient.call(configuration: configuration, tool: args[1], arguments: arguments)))
    default: throw ControlFailure("Usage: mimpli [--dev|--prod|--config <path>] state|tools|mcp|call <tool> ['{...}']")
    }
} catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
