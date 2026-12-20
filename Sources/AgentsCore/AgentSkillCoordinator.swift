import AgentSkills
import Foundation

public enum AgentSkillCoordinator {
    public static func installBundledSkills() {
        guard let resources = Bundle.main.resourceURL, let executable = Bundle.main.executableURL else { return }
        let source = resources.appendingPathComponent("Skills", isDirectory: true)
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let channel = Bundle.main.bundleIdentifier == "com.agentdouble.termia" ? "prod" : "dev"
        do {
            let result = try SkillInstaller().install(bundledAt: source, channel: channel,
                helper: executable.deletingLastPathComponent().appendingPathComponent("MimpliControl"))
            for entry in result where entry.status == "conflict" {
                NSLog("Mimpli skill %@ for %@: %@ (%@)", entry.skill, entry.agent, entry.message ?? entry.status, entry.path)
            }
        } catch { NSLog("Mimpli skills could not be installed: %@", error.localizedDescription) }
    }
}
