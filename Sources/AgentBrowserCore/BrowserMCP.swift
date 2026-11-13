import Foundation

public enum BrowserMCP {
    /// MCP over newline-delimited JSON-RPC. Stdout contains protocol messages only.
    public static func run(configuration: String) {
        while let line = readLine() {
            guard line.utf8.count < BrowserSocket.maximumMessage else { continue }
            do {
                let request = try BrowserJSON.object(Data(line.utf8))
                if let response = handle(request, configuration: configuration) {
                    var data = try BrowserJSON.encode(response); data.append(10)
                    try FileHandle.standardOutput.write(contentsOf: data)
                }
            } catch {
                let response: [String: Any] = ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Invalid JSON-RPC message."]]
                if var data = try? BrowserJSON.encode(response) { data.append(10); try? FileHandle.standardOutput.write(contentsOf: data) }
            }
        }
    }

    public static func handle(_ request: [String: Any], configuration: String) -> [String: Any]? {
        guard let id = request["id"] else { return nil }
        var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch request["method"] as? String {
        case "initialize":
            let params = request["params"] as? [String: Any] ?? [:]
            let requested = params["protocolVersion"] as? String ?? "2025-06-18"
            let negotiated = ["2024-11-05", "2025-03-26", "2025-06-18"].contains(requested) ? requested : "2025-06-18"
            response["result"] = ["protocolVersion": negotiated, "capabilities": ["tools": [:]],
                                  "serverInfo": ["name": "termish-browser", "version": "1.0.0"], "instructions": BrowserTools.instructions] as [String: Any]
        case "ping": response["result"] = [:] as [String: Any]
        case "tools/list": response["result"] = ["tools": BrowserTools.definitions]
        case "tools/call":
            do {
                let params = request["params"] as? [String: Any] ?? [:]
                guard let tool = params["name"] as? String else { throw BrowserFailure("Missing tool name.") }
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                try BrowserTools.validate(tool: tool, arguments: arguments)
                response["result"] = try BrowserClient.call(access: BrowserAccess.read(configuration), tool: tool, arguments: arguments)
            } catch { response["result"] = BrowserTools.failure(error) }
        default: response["error"] = ["code": -32601, "message": "Method not found."]
        }
        return response
    }
}
