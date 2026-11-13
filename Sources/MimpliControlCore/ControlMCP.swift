import Foundation

public enum ControlMCP {
    public static func run(configuration: String) {
        while let line = readLine() {
            do {
                guard line.utf8.count < ControlSocket.maximumMessage else { throw ControlFailure("Message too large.") }
                if let response = handle(try ControlJSON.object(Data(line.utf8)), configuration: configuration) { try write(response) }
            } catch { try? write(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Invalid JSON-RPC message."]]) }
        }
    }
    private static func write(_ value: [String: Any]) throws {
        var data = try ControlJSON.encode(value); data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
    public static func handle(_ request: [String: Any], configuration: String) -> [String: Any]? {
        guard let id = request["id"] else { return nil }
        var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch request["method"] as? String {
        case "initialize":
            let version = (request["params"] as? [String: Any])?["protocolVersion"] as? String ?? "2025-06-18"
            response["result"] = ["protocolVersion": ["2024-11-05", "2025-03-26", "2025-06-18"].contains(version) ? version : "2025-06-18",
                "capabilities": ["tools": [:]], "serverInfo": ["name": "mimpli", "version": "1.0.0"], "instructions": ControlTools.instructions] as [String: Any]
        case "ping": response["result"] = [:] as [String: Any]
        case "tools/list": response["result"] = ["tools": ControlTools.definitions]
        case "tools/call":
            do {
                let params = request["params"] as? [String: Any] ?? [:]
                guard let tool = params["name"] as? String else { throw ControlFailure("Missing tool name.") }
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let result = try ControlClient.call(configuration: configuration, tool: tool, arguments: arguments)
                response["result"] = ["content": [["type": "text", "text": try ControlJSON.string(result)]], "structuredContent": result]
            } catch { response["result"] = ["isError": true, "content": [["type": "text", "text": error.localizedDescription]]] }
        default: response["error"] = ["code": -32601, "message": "Method not found."]
        }
        return response
    }
}
