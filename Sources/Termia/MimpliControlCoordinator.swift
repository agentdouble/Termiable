import Foundation
import MimpliControlCore

final class MimpliControlCoordinator {
    static let shared = MimpliControlCoordinator()
    private var service: ControlService?
    private var configuration: URL?

    @MainActor func start(workspace: WorkspaceController) throws {
        guard service == nil else { return }
        let bundle = Bundle.main.bundleIdentifier ?? ""
        // Disposable integration apps use their own discovery file so a test
        // cannot replace another checkout's live Dev connection.
        let testPath = bundle != "com.agentdouble.termia" && bundle != "com.agentdouble.termish.dev"
            ? ProcessInfo.processInfo.environment["MIMPLI_TEST_CONTROL_CONFIG"] : nil
        let config = testPath.map { URL(fileURLWithPath: $0) }
            ?? ControlAccess.configuration(dev: bundle != "com.agentdouble.termia")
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
        guard let configuration, let executable = Bundle.main.executableURL else { return [:] }
        return ["MIMPLI_CONTROL_CONFIG": configuration.path,
                "MIMPLI_CONTROL_HELPER": executable.deletingLastPathComponent().appendingPathComponent("MimpliControl").path]
    }
    func stop() {
        service?.stop(); service = nil
        if let configuration { try? FileManager.default.removeItem(at: configuration) }
        configuration = nil
    }
}
