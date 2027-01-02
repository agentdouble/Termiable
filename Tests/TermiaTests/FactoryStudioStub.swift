import Foundation
import Network

/// A Factory Studio with a board in memory, on a port of its own: tests never reach the real application.
final class FactoryStudioStub: @unchecked Sendable {
    private let queue = DispatchQueue(label: "FactoryStudioStub")
    private let listener: NWListener
    private var tickets: [[String: Any]] = []
    private var received: [(path: String, body: [String: Any])] = []
    private var failures: [String: String] = [:]
    private var silentPaths: Set<String> = []
    private var agents: [[String: Any]] = []
    private var pausedAll = false
    private var executions: [[String: Any]] = []

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            receive(connection, Data())
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        listen(["simple", "standard", "complexe", "maximal"].map { ("Dev " + $0, "todo", $0) })
    }

    func stop() { listener.cancel() }

    // MARK: Board

    var posts: [(path: String, body: [String: Any])] { queue.sync { received } }
    func ticket(_ id: String) -> [String: Any]? { queue.sync { tickets.first { $0["id"] as? String == id } } }

    func listen(_ stations: [(name: String, column: String, level: String?)]) {
        queue.sync {
            agents = stations.map { station in
                var trigger: [String: Any] = ["id": UUID().uuidString, "type": "kanban", "kanbanEvent": "column_entered", "kanbanColumn": station.column]
                trigger["kanbanLevel"] = station.level
                return ["agentId": UUID().uuidString, "agentName": station.name, "enabled": true, "status": "idle", "triggers": [trigger], "queue": [Any]()]
            }
        }
    }

    @discardableResult
    func add(_ title: String, project: String, status: String = "todo", fields: [String: Any] = [:]) -> String {
        let id = UUID().uuidString
        let ticket: [String: Any] = [
            "id": id, "title": title, "description": "", "status": status, "project_path": project,
            "project_name": URL(fileURLWithPath: project).lastPathComponent, "created_at": "2027-01-02T07:00:00Z", "updated_at": "2027-01-02T07:00:00Z",
        ]
        queue.sync { tickets.insert(ticket.merging(fields) { _, new in new }, at: 0) }
        return id
    }

    func change(_ id: String, _ fields: [String: Any]) {
        queue.sync {
            guard let index = tickets.firstIndex(where: { $0["id"] as? String == id }) else { return }
            tickets[index].merge(fields) { _, new in new }
        }
    }

    func remove(_ id: String) { queue.sync { tickets.removeAll { $0["id"] as? String == id } } }
    func refuse(_ path: String, _ message: String) { queue.sync { failures[path] = message } }
    func ignore(_ path: String) { queue.sync { _ = silentPaths.insert(path) } }
    func pause() { queue.sync { pausedAll = true } }
    func run(_ id: String, _ execution: [String: Any]) { queue.sync { executions.append(execution.merging(["runId": id]) { _, id in id }) } }

    // MARK: HTTP

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return isComplete ? connection.cancel() : receive(connection, buffer)
            }
            let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let length = lines.first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            let body = buffer[end.upperBound...]
            guard body.count >= length else { return receive(connection, buffer) }
            let words = lines[0].components(separatedBy: " ")
            let target = URLComponents(string: words[1])!
            let json = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any]
            if silentPaths.contains(target.path) { return }
            let (status, value) = answer(words[0], target.path, json ?? [:])
            let payload = try! JSONSerialization.data(withJSONObject: value)
            let head = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\nX-Factory-Studio: 1\r\n\r\n"
            connection.send(content: Data(head.utf8) + payload, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func answer(_ method: String, _ path: String, _ body: [String: Any]) -> (Int, Any) {
        if method == "POST" { received.append((path, body)) }
        if let failure = failures[path] { return (400, ["error": failure]) }
        func edit(_ change: (inout [String: Any]) -> Void) -> (Int, Any) {
            guard let index = tickets.firstIndex(where: { $0["id"] as? String == body["id"] as? String }) else { return (404, ["error": "Ticket Kanban introuvable"]) }
            change(&tickets[index])
            return (200, tickets[index])
        }
        switch (method, path) {
        case ("GET", "/health"): return (200, ["ok": true, "pid": 1, "apiURL": url.absoluteString, "dataDirectory": "/tmp"])
        case ("GET", "/v1/kanban"):
            return (200, ["document": ["version": 1, "tickets": tickets, "pause": ["all": pausedAll, "projects": [Any]()]], "tickets": tickets])
        case ("GET", "/v1/kanban/triggers"): return (200, agents)
        case ("GET", "/v1/status"): return (200, ["apiURL": "", "executions": executions, "runs": [Any]()])
        case ("POST", "/v1/kanban/tickets"):
            var ticket: [String: Any] = [
                "id": UUID().uuidString, "created_at": "2027-01-02T07:00:00Z", "updated_at": "2027-01-02T07:00:00Z",
                "tags": ["niveau:\(body["level"] as? String ?? "")"],
            ]
            for (key, field) in ["title": "title", "description": "description", "status": "status", "priority": "priority",
                                 "projectPath": "project_path", "projectName": "project_name"] { ticket[field] = body[key] }
            tickets.insert(ticket, at: 0)
            return (201, ticket)
        case ("POST", "/v1/kanban/tickets/update"):
            return edit { ticket in
                if let level = body["level"] as? String { ticket["tags"] = ["niveau:\(level)"] }
                if let priority = body["priority"] { ticket["priority"] = priority }
                if let text = body["replyText"] as? String {
                    let reply: [String: Any] = ["id": UUID().uuidString, "author": body["replyAuthor"] ?? "user", "text": text, "created_at": "2027-01-02T08:00:00Z"]
                    ticket["replies"] = (ticket["replies"] as? [[String: Any]] ?? []) + [reply]
                    if body["replyAuthor"] as? String == "user" {
                        ticket["needs_attention"] = nil
                        ticket["error"] = nil
                    }
                }
            }
        case ("POST", "/v1/kanban/tickets/move"):
            return edit { $0["status"] = body["status"] }
        default: return (404, ["error": "Route introuvable : \(method) \(path)"])
        }
    }
}
