import Foundation

public enum CTOFactoryStudioError: LocalizedError, Equatable {
    /// Nobody answers: the application is closed.
    case unreachable
    /// The request was sent but its answer never came: it may have been applied.
    case noAnswer
    /// Factory Studio refused the request, in its own words.
    case refused(String)
    case unexpectedAnswer

    public var errorDescription: String? {
        switch self {
        case .unreachable:
            return "Factory Studio n’est pas joignable : l’application est probablement fermée. Ouvre Factory Studio, puis réessaie. Rien n’a été enregistré."
        case .noAnswer:
            return "Factory Studio n’a pas répondu à temps. La demande a peut-être été prise en compte : vérifie avec `cto_kanban_list` avant de la refaire."
        case .refused(let reason):
            return "Factory Studio a refusé la demande : \(reason)"
        case .unexpectedAnswer:
            return "Réponse inattendue de Factory Studio : sa version n’est peut-être pas compatible avec Termiable."
        }
    }
}

/// Talks to the local server of a running Factory Studio. The `factory` command is not used on purpose: when the app
/// is closed it edits the board file by itself, and a failure would look like a success.
/// Mirrored by `Platform/Termiable.Core/Cto/CtoFactoryStudioClient.cs`.
public struct CTOFactoryStudioClient: Sendable {
    public static let bundleIdentifier = "com.agentdouble.factory-studio"

    /// Addresses to try, best first. Read at each call: the port changes when 19420 is already taken.
    let addresses: @Sendable () -> [URL]
    let timeout: TimeInterval

    public init(addresses: @escaping @Sendable () -> [URL] = { Self.discoverAddresses() }, timeout: TimeInterval = 10) {
        self.addresses = addresses
        self.timeout = timeout
    }

    public static func discoverAddresses(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        if let override = environment["FACTORY_API_URL"], !override.isEmpty {
            return [loopbackURL(override)].compactMap { $0 }
        }
        let folder = environment["FACTORY_DATA_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent("Library/Application Support/\(bundleIdentifier)", isDirectory: true)
        struct ServerInfo: Decodable { let apiURL: String }
        let announced = (try? Data(contentsOf: folder.appendingPathComponent("server.json")))
            .flatMap { try? JSONDecoder().decode(ServerInfo.self, from: $0) }
            .flatMap { loopbackURL($0.apiURL) }
        var addresses = [announced, loopbackURL("http://127.0.0.1:19420")].compactMap { $0 }
        if addresses.count == 2, addresses[0] == addresses[1] { addresses.removeLast() }
        return addresses
    }

    /// Tickets hold the instructions given to agents: they never leave this machine.
    private static func loopbackURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme == "http", url.host == "127.0.0.1" else { return nil }
        return url
    }

    // MARK: Board

    /// Address of the running application.
    public func connect() async throws -> URL {
        struct Health: Decodable { let ok: Bool }
        for address in addresses() {
            guard let (data, response) = try? await Self.session.data(for: request(address, "/health", timeout: min(timeout, 3))),
                  (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Factory-Studio") != nil,
                  (try? JSONDecoder().decode(Health.self, from: data))?.ok == true else { continue }
            return address
        }
        throw CTOFactoryStudioError.unreachable
    }

    func board() async throws -> CTOKanbanBoard {
        struct Response: Decodable {
            struct Document: Decodable {
                struct Pause: Decodable { let all: Bool? }
                let pause: Pause?
            }
            let document: Document
            let tickets: [CTOKanbanTicket]
        }
        let response: Response = try await call("/v1/kanban")
        return CTOKanbanBoard(tickets: response.tickets, isPaused: response.document.pause?.all ?? false)
    }

    func listeners() async throws -> [CTOKanbanListener] {
        try await call("/v1/kanban/triggers")
    }

    func executions(runID: String) async throws -> [CTOKanbanExecution] {
        struct Response: Decodable { let executions: [CTOKanbanExecution] }
        let response: Response = try await call("/v1/status", query: [URLQueryItem(name: "run", value: runID)])
        return response.executions.filter { $0.runId == runID }
    }

    func create(_ fields: [String: String]) async throws -> CTOKanbanTicket {
        try await call("/v1/kanban/tickets", body: fields)
    }

    func update(_ id: UUID, _ fields: [String: Any]) async throws -> CTOKanbanTicket {
        try await call("/v1/kanban/tickets/update", body: fields.merging(["id": id.uuidString]) { _, id in id })
    }

    func move(_ id: UUID, to column: CTOKanbanColumn) async throws -> CTOKanbanTicket {
        try await call("/v1/kanban/tickets/move", body: ["id": id.uuidString, "status": column.rawValue])
    }

    // MARK: Transport

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // A system proxy must not stand between two local applications.
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private func request(_ address: URL, _ path: String, query: [URLQueryItem] = [], timeout: TimeInterval) -> URLRequest {
        var components = URLComponents(url: address, resolvingAgainstBaseURL: false)!
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        return URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    }

    private struct Failure: Decodable { let error: String }

    private func call<Response: Decodable>(_ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil) async throws -> Response {
        var request = request(try await connect(), path, query: query, timeout: timeout)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch let error as URLError where error.code == .cannotConnectToHost {
            throw CTOFactoryStudioError.unreachable
        } catch {
            throw CTOFactoryStudioError.noAnswer
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            guard let failure = try? JSONDecoder().decode(Failure.self, from: data) else { throw CTOFactoryStudioError.unexpectedAnswer }
            throw CTOFactoryStudioError.refused(failure.error)
        }
        guard let value = try? JSONDecoder().decode(Response.self, from: data) else { throw CTOFactoryStudioError.unexpectedAnswer }
        return value
    }
}
