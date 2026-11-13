import Foundation
import MimpliControlCore

final class MimpliControlCoordinator {
    static let shared = MimpliControlCoordinator()
    private var service: ControlService?
    private var configuration: URL?

    @MainActor func start(workspace: WorkspaceController) throws {
        guard service == nil else { return }
        let config = ControlAccess.configuration(dev: Bundle.main.bundleIdentifier != "com.agentdouble.termia")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: config.deletingLastPathComponent().path)
        let created = try ControlService { [weak workspace] tool, arguments in
            guard let workspace else { throw ControlFailure("Mimpli workspace is unavailable.") }
            return try await workspace.performControl(tool, arguments: arguments)
        }
        do { try created.access.write(to: config); service = created; configuration = config }
        catch { created.stop(); throw error }
    }
    var environment: [String: String] {
        configuration.map { ["MIMPLI_CONTROL_CONFIG": $0.path] } ?? [:]
    }
    func stop() {
        service?.stop(); service = nil
        if let configuration { try? FileManager.default.removeItem(at: configuration) }
        configuration = nil
    }
}
