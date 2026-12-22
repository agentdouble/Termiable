import Foundation
import AgentBrowserCore

public enum ChromiumRuntime {
    public struct Location: Sendable {
        public let framework: URL
        public let helper: URL
    }
    private struct Manifest: Decodable { let chromium: String }
    public static var version: String {
        let url = Bundle.module.url(forResource: "Resources", withExtension: nil)!.appendingPathComponent("manifest.json")
        return (try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)).chromium) ?? ""
    }

    /// CEF stays inside the signed app so its standard macOS sandbox can read it.
    /// Nothing is loaded until the first browser tab is opened.
    public static func prepare() async throws -> Location {
        let frameworks = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks")
        let framework = frameworks.appendingPathComponent("Chromium Embedded Framework.framework")
        let helper = frameworks.appendingPathComponent("Mimpli Chromium Helper.app/Contents/MacOS/MimpliChromiumHelper")
        guard FileManager.default.fileExists(atPath: framework.appendingPathComponent("Chromium Embedded Framework").path),
              FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw BrowserFailure("Le moteur Chromium est introuvable. Réinstallez l’application pour utiliser les onglets Chrome.")
        }
        return Location(framework: framework, helper: helper)
    }
}
